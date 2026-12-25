//! Classic Shadowsocks TCP AEAD (SIP004/SIP007). Each direction has its
//! own salt and record sequence. No background tasks outlive the socket.

use crate::{Node, Stream, socks_addr};
use boring::{hash::MessageDigest, pkcs5, symm::Cipher};
use ring::{
    aead, hkdf,
    rand::{SecureRandom, SystemRandom},
};
use std::{
    io,
    pin::Pin,
    task::{Context, Poll, ready},
};
use tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt, ReadBuf};

const MAX_CHUNK: usize = 0x3fff;
const TAG: usize = 16;

fn algorithm(node: &Node) -> Option<&'static aead::Algorithm> {
    match node.options.get("cipher")?.to_ascii_lowercase().as_str() {
        "aes-128-gcm" => Some(&aead::AES_128_GCM),
        "aes-256-gcm" => Some(&aead::AES_256_GCM),
        "chacha20-ietf-poly1305" => Some(&aead::CHACHA20_POLY1305),
        _ => None,
    }
}

pub(crate) fn supports(node: &Node) -> bool {
    node.kind == "ss"
        && !node.password.is_empty()
        && algorithm(node).is_some()
        && node
            .options
            .get("network")
            .is_none_or(|s| s.eq_ignore_ascii_case("tcp"))
        && ["plugin", "flow", "reality"]
            .iter()
            .all(|k| node.options.get(*k).is_none_or(String::is_empty))
        && node
            .options
            .get("tls")
            .is_none_or(|s| s == "0" || s.eq_ignore_ascii_case("false"))
}

fn invalid() -> io::Error {
    io::Error::from(io::ErrorKind::InvalidData)
}

struct Master {
    algorithm: &'static aead::Algorithm,
    key: Vec<u8>,
}

impl Master {
    fn new(node: &Node) -> io::Result<Self> {
        let algorithm = algorithm(node).ok_or_else(invalid)?;
        // SIP004 uses unsalted EVP_BytesToKey(MD5, 1). This argument only
        // sets the output key length. Record encryption is handled by ring.
        let size = if algorithm.key_len() == 16 {
            Cipher::aes_128_gcm()
        } else {
            Cipher::aes_256_gcm()
        };
        let key = pkcs5::bytes_to_key(
            size,
            MessageDigest::md5(),
            node.password.as_bytes(),
            None,
            1,
        )
        .map_err(io::Error::other)?
        .key;
        Ok(Self { algorithm, key })
    }

    fn session(&self, salt: &[u8]) -> io::Result<Session> {
        let prk = hkdf::Salt::new(hkdf::HKDF_SHA1_FOR_LEGACY_USE_ONLY, salt).extract(&self.key);
        let okm = prk
            .expand(&[b"ss-subkey"], self.algorithm)
            .map_err(|_| invalid())?;
        Ok(Session {
            key: aead::LessSafeKey::new(okm.into()),
            counter: 0,
        })
    }
}

struct Session {
    key: aead::LessSafeKey,
    counter: u128,
}

impl Session {
    fn next(&mut self) -> io::Result<aead::Nonce> {
        if self.counter >= 1 << 96 {
            return Err(invalid());
        }
        let mut bytes = [0; 12];
        bytes.copy_from_slice(&self.counter.to_le_bytes()[..12]);
        self.counter += 1;
        Ok(aead::Nonce::assume_unique_for_key(bytes))
    }

    fn encode(&mut self, data: &[u8], output: &mut Vec<u8>) -> io::Result<()> {
        if data.len() > MAX_CHUNK {
            return Err(invalid());
        }
        for part in [&(data.len() as u16).to_be_bytes()[..], data] {
            let nonce = self.next()?;
            let offset = output.len();
            output.extend_from_slice(part);
            let tag = self
                .key
                .seal_in_place_separate_tag(nonce, aead::Aad::empty(), &mut output[offset..])
                .map_err(|_| invalid())?;
            output.extend_from_slice(tag.as_ref());
        }
        Ok(())
    }

    fn open(&mut self, data: &mut [u8]) -> io::Result<()> {
        let nonce = self.next()?;
        self.key
            .open_in_place(nonce, aead::Aad::empty(), data)
            .map_err(|_| invalid())?;
        Ok(())
    }
}

enum Receive {
    Salt(Master, Vec<u8>),
    Length,
    Payload,
    Plaintext,
    Closed,
}

struct Connection {
    inner: Stream,
    tx: Session,
    output: Vec<u8>,
    sent: usize,
    rx: Option<Session>,
    stage: Receive,
    input: Vec<u8>,
    offset: usize,
}

pub(crate) async fn connect(
    mut stream: Stream,
    node: &Node,
    host: &str,
    port: u16,
) -> io::Result<Stream> {
    if !supports(node) {
        return Err(io::ErrorKind::Unsupported.into());
    }
    let address = socks_addr(host, port)?;
    let master = Master::new(node)?;
    let mut salt = vec![0; master.algorithm.key_len()];
    SystemRandom::new()
        .fill(&mut salt)
        .map_err(|_| io::Error::other("salt generation failed"))?;
    let mut tx = master.session(&salt)?;
    let mut output = salt.clone();
    tx.encode(&address, &mut output)?;
    stream.write_all(&output).await?;
    stream.flush().await?;
    output.clear();
    Ok(Box::new(Connection {
        inner: stream,
        tx,
        output,
        sent: 0,
        rx: None,
        input: vec![0; salt.len()],
        stage: Receive::Salt(master, salt),
        offset: 0,
    }))
}

impl Connection {
    fn drain(&mut self, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        while self.sent < self.output.len() {
            let n = ready!(Pin::new(&mut self.inner).poll_write(cx, &self.output[self.sent..]))?;
            if n == 0 {
                return Poll::Ready(Err(io::ErrorKind::WriteZero.into()));
            }
            self.sent += n;
        }
        self.output.clear();
        self.sent = 0;
        Poll::Ready(Ok(()))
    }

    fn advance(&mut self) -> io::Result<()> {
        // Authentication failure is terminal. No partially decoded bytes
        // may be returned or reinterpreted as the next record.
        let stage = std::mem::replace(&mut self.stage, Receive::Closed);
        self.offset = 0;
        let (next, size) = match stage {
            Receive::Salt(master, sent) => {
                if self.input == sent {
                    return Err(invalid());
                }
                self.rx = Some(master.session(&self.input)?);
                (Receive::Length, 2 + TAG)
            }
            Receive::Length => {
                self.rx
                    .as_mut()
                    .ok_or_else(invalid)?
                    .open(&mut self.input)?;
                let size = usize::from(u16::from_be_bytes([self.input[0], self.input[1]]));
                if size > MAX_CHUNK {
                    return Err(invalid());
                }
                (Receive::Payload, size + TAG)
            }
            Receive::Payload => {
                self.rx
                    .as_mut()
                    .ok_or_else(invalid)?
                    .open(&mut self.input)?;
                (Receive::Plaintext, self.input.len() - TAG)
            }
            _ => return Err(invalid()),
        };
        self.stage = next;
        self.input.resize(size, 0);
        Ok(())
    }
}

impl AsyncRead for Connection {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        dst: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        if dst.remaining() == 0 {
            return Poll::Ready(Ok(()));
        }
        loop {
            if matches!(this.stage, Receive::Closed) {
                return Poll::Ready(Ok(()));
            }
            if matches!(this.stage, Receive::Plaintext) {
                let n = (this.input.len() - this.offset).min(dst.remaining());
                dst.put_slice(&this.input[this.offset..this.offset + n]);
                this.offset += n;
                if this.offset == this.input.len() {
                    this.input.resize(2 + TAG, 0);
                    this.offset = 0;
                    this.stage = Receive::Length;
                }
                if n > 0 {
                    return Poll::Ready(Ok(()));
                }
                continue;
            }
            while this.offset < this.input.len() {
                let mut buf = ReadBuf::new(&mut this.input[this.offset..]);
                ready!(Pin::new(&mut this.inner).poll_read(cx, &mut buf))?;
                if buf.filled().is_empty() {
                    let clean = this.offset == 0
                        && matches!(this.stage, Receive::Length | Receive::Salt(..));
                    this.stage = Receive::Closed;
                    return Poll::Ready(if clean {
                        Ok(())
                    } else {
                        Err(io::ErrorKind::UnexpectedEof.into())
                    });
                }
                this.offset += buf.filled().len();
            }
            this.advance()?;
        }
    }
}

impl AsyncWrite for Connection {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        src: &[u8],
    ) -> Poll<io::Result<usize>> {
        let this = self.get_mut();
        ready!(this.drain(cx))?;
        let n = src.len().min(MAX_CHUNK);
        if n > 0 {
            if let Err(error) = this.tx.encode(&src[..n], &mut this.output) {
                this.output.clear();
                return Poll::Ready(Err(error));
            }
            // One bounded frame can remain buffered until the next write,
            // flush or shutdown, just as with an AsyncWrite BufWriter.
            if let Poll::Ready(result) = this.drain(cx) {
                result?;
            }
        }
        Poll::Ready(Ok(n))
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        ready!(this.drain(cx))?;
        Pin::new(&mut this.inner).poll_flush(cx)
    }

    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        ready!(this.drain(cx))?;
        Pin::new(&mut this.inner).poll_shutdown(cx)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::{
        io::{AsyncReadExt, duplex},
        net::{TcpListener, TcpStream},
        time::{Duration, timeout},
    };

    const CIPHERS: [&str; 3] = ["aes-128-gcm", "aes-256-gcm", "chacha20-ietf-poly1305"];

    fn node(cipher: &str) -> Node {
        Node {
            kind: "ss".into(),
            password: "pass-demo".into(),
            options: [("cipher".into(), cipher.into())].into(),
            ..Node::default()
        }
    }

    #[test]
    fn classic_aead_only() {
        for cipher in CIPHERS {
            assert!(supports(&node(cipher)));
        }
        for cipher in ["aes-256-cfb", "aes-192-gcm", "2022-blake3-aes-128-gcm", ""] {
            assert!(!supports(&node(cipher)));
        }
        let mut ss = node(CIPHERS[0]);
        ss.options.insert("plugin".into(), "obfs".into());
        assert!(!supports(&ss));
    }

    #[test]
    fn independent_sip004_vectors() {
        // Generated independently with Python hashlib, hmac and cryptography.
        let vectors = [
            "b5a833f153a2ae7204376e0a90f9eedd48baf71d6b7786a824fffe50c4912a18957479c22c",
            "972b12818e2a9c6bc676483015d4b2872563142b5f5cdfb4cb3fa0e321dfc36a41fb89dc65",
            "365b93777371513b5a575145ec9774a05f7540af2eac95b56c33400a91899afd0b0737932a",
        ];
        for (cipher, vector) in CIPHERS.into_iter().zip(vectors) {
            let master = Master::new(&node(cipher)).unwrap();
            let salt: Vec<_> = (0..master.algorithm.key_len() as u8).collect();
            let mut output = Vec::new();
            master
                .session(&salt)
                .unwrap()
                .encode(b"abc", &mut output)
                .unwrap();
            let expected: Vec<_> = vector
                .as_bytes()
                .chunks_exact(2)
                .map(|hex| u8::from_str_radix(std::str::from_utf8(hex).unwrap(), 16).unwrap())
                .collect();
            assert_eq!(output, expected);
        }
    }

    async fn read_record(server: &mut TcpStream, session: &mut Session) -> Vec<u8> {
        let mut header = [0; 2 + TAG];
        server.read_exact(&mut header).await.unwrap();
        session.open(&mut header).unwrap();
        let n = usize::from(u16::from_be_bytes([header[0], header[1]]));
        assert!(n <= MAX_CHUNK);
        let mut data = vec![0; n + TAG];
        server.read_exact(&mut data).await.unwrap();
        session.open(&mut data).unwrap();
        data.truncate(n);
        data
    }

    #[tokio::test]
    async fn loopback_bidirectional_with_multiframe_and_drop() {
        for cipher in CIPHERS {
            let node = node(cipher);
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let tcp = TcpStream::connect(listener.local_addr().unwrap())
                .await
                .unwrap();
            let (mut server, _) = listener.accept().await.unwrap();
            let mut client = connect(Box::new(tcp), &node, "test.example", 443)
                .await
                .unwrap();
            let master = Master::new(&node).unwrap();
            let mut salt = vec![0; master.algorithm.key_len()];
            server.read_exact(&mut salt).await.unwrap();
            let mut rx = master.session(&salt).unwrap();
            assert_eq!(
                read_record(&mut server, &mut rx).await,
                b"\x03\x0ctest.example\x01\xbb"
            );
            let payload = vec![0x7a; MAX_CHUNK + 21];
            client.write_all(&payload).await.unwrap();
            client.flush().await.unwrap();
            assert_eq!(
                read_record(&mut server, &mut rx).await,
                payload[..MAX_CHUNK]
            );
            assert_eq!(
                read_record(&mut server, &mut rx).await,
                payload[MAX_CHUNK..]
            );

            let mut response = vec![0x22; salt.len()];
            let mut tx = master.session(&response).unwrap();
            tx.encode(b"response", &mut response).unwrap();
            tx.encode(b"!", &mut response).unwrap();
            for part in response.chunks(7) {
                server.write_all(part).await.unwrap();
            }
            let mut msg = [0; 9];
            client.read_exact(&mut msg[..2]).await.unwrap();
            client.read_exact(&mut msg[2..]).await.unwrap();
            assert_eq!(&msg, b"response!");
            drop(client);
            assert_eq!(
                timeout(Duration::from_secs(1), server.read(&mut msg))
                    .await
                    .unwrap()
                    .unwrap(),
                0
            );
        }
    }

    #[tokio::test]
    async fn partial_writes_flush_and_truncation_is_an_error() {
        let node = node(CIPHERS[0]);
        let (local, mut server) = duplex(96);
        let mut client = connect(Box::new(local), &node, "test.example", 443)
            .await
            .unwrap();
        let master = Master::new(&node).unwrap();
        let payload = vec![0x55; MAX_CHUNK + 3];
        let (mut wire, ()) = tokio::join!(
            async {
                let mut wire = Vec::new();
                server.read_to_end(&mut wire).await.unwrap();
                wire
            },
            async {
                client.write_all(&payload).await.unwrap();
                client.shutdown().await.unwrap();
            }
        );
        let (salt, frames) = wire.split_at_mut(master.algorithm.key_len());
        let mut expected = Vec::new();
        let mut tx = master.session(salt).unwrap();
        tx.encode(b"\x03\x0ctest.example\x01\xbb", &mut expected)
            .unwrap();
        for data in payload.chunks(MAX_CHUNK) {
            tx.encode(data, &mut expected).unwrap();
        }
        assert_eq!(frames, expected);

        let mut response = vec![0x22; master.algorithm.key_len()];
        master
            .session(&response)
            .unwrap()
            .encode(b"xyz", &mut response)
            .unwrap();
        response.pop();
        server.write_all(&response).await.unwrap();
        server.shutdown().await.unwrap();
        let mut out = Vec::new();
        assert_eq!(
            client.read_to_end(&mut out).await.unwrap_err().kind(),
            io::ErrorKind::UnexpectedEof
        );
        assert!(out.is_empty());
    }

    #[tokio::test]
    async fn rejects_invalid_tags_and_reflected_salt_before_delivering_plaintext() {
        let node = node(CIPHERS[0]);
        let master = Master::new(&node).unwrap();
        for corrupt in [Some(17), Some(36), None] {
            let (local, mut server) = duplex(1024);
            let mut client = connect(Box::new(local), &node, "test.example", 443)
                .await
                .unwrap();
            let mut response = vec![0x31; 16];
            if let Some(index) = corrupt {
                master
                    .session(&response)
                    .unwrap()
                    .encode(b"abc", &mut response)
                    .unwrap();
                response[16 + index] ^= 1;
            } else {
                server.read_exact(&mut response).await.unwrap();
            }
            server.write_all(&response).await.unwrap();
            server.shutdown().await.unwrap();
            let mut bytes = Vec::new();
            let err = client.read_to_end(&mut bytes).await.unwrap_err();
            assert_eq!(err.kind(), io::ErrorKind::InvalidData);
            assert!(bytes.is_empty());
        }
    }
}
