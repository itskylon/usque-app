//! VMess AEAD TCP client. TLS and WebSocket, when requested, wrap the transport
//! before this layer. Wire layout follows v2fly/v2ray-core proxy/vmess/{aead,encoding}.
use std::{
    io::{self, ErrorKind},
    net::IpAddr,
    pin::Pin,
    task::{Context, Poll, ready},
    time::{SystemTime, UNIX_EPOCH},
};

use boring::{
    hash::{MessageDigest, hash},
    symm,
};
use ring::{
    aead, digest, hmac,
    rand::{SecureRandom, SystemRandom},
};
use tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt, ReadBuf};
use uuid::Uuid;

use crate::{Node, Stream};

const TAG: usize = 16;
const MAX_PAYLOAD: usize = 16 * 1024 - TAG - 2;

#[derive(Clone, Copy)]
enum Security {
    Aes = 3,
    ChaCha = 4,
}

fn settings(node: &Node) -> Option<(Uuid, Security)> {
    let opt = |key: &str| node.options.get(key).map(String::as_str);
    if node.kind != "vmess"
        || opt("alterId").unwrap_or("0") != "0"
        || !matches!(opt("network").unwrap_or("tcp"), "tcp" | "ws")
        || ["flow", "plugin", "reality"]
            .iter()
            .any(|k| opt(k).is_some_and(|s| !s.is_empty()))
    {
        return None;
    }
    let uuid = Uuid::parse_str(opt("uuid")?).ok()?;
    let cipher = match opt("cipher")
        .unwrap_or("auto")
        .to_ascii_lowercase()
        .as_str()
    {
        "auto" | "aes-128-gcm" => Security::Aes,
        "chacha20-poly1305" => Security::ChaCha,
        _ => return None,
    };
    Some((uuid, cipher))
}

pub(crate) fn supports(node: &Node) -> bool {
    settings(node).is_some()
}

fn invalid() -> io::Error {
    io::Error::new(
        ErrorKind::InvalidData,
        "invalid or unauthenticated VMess frame",
    )
}

fn md5(bytes: &[u8]) -> io::Result<[u8; 16]> {
    hash(MessageDigest::md5(), bytes)
        .map_err(io::Error::other)?
        .as_ref()
        .try_into()
        .map_err(|_| invalid())
}

// Each path component keys an HMAC whose hash is the previous HMAC. All
// components are fixed short labels or fixed-width fields, under 64 bytes.
fn kdf(data: &[u8], path: &[&[u8]]) -> [u8; 32] {
    let Some((key, parent)) = path.split_last() else {
        let root = hmac::Key::new(hmac::HMAC_SHA256, b"VMess AEAD KDF");
        return hmac::sign(&root, data)
            .as_ref()
            .try_into()
            .expect("SHA-256");
    };
    let mut inner = [0x36; 64];
    let mut outer = [0x5c; 64];
    for (i, byte) in key.iter().enumerate() {
        inner[i] ^= byte;
        outer[i] ^= byte;
    }
    let mid = kdf(&[&inner[..], data].concat(), parent);
    kdf(&[&outer[..], &mid[..]].concat(), parent)
}

fn auth_id(key: &[u8], timestamp: u64, salt: &[u8]) -> io::Result<[u8; 16]> {
    let mut block = [0; 16];
    block[..8].copy_from_slice(&timestamp.to_be_bytes());
    block[8..12].copy_from_slice(salt);
    let mut crc = !0u32;
    for byte in &block[..12] {
        crc ^= u32::from(*byte);
        for _ in 0..8 {
            crc = (crc >> 1) ^ if crc & 1 == 1 { 0xedb88320 } else { 0 };
        }
    }
    block[12..].copy_from_slice(&(!crc).to_be_bytes());
    let aes_key = kdf(key, &[b"AES Auth ID Encryption"]);
    // VMess encrypts exactly one block. Discard the separate PKCS#7 padding block.
    let id = symm::encrypt(symm::Cipher::aes_128_ecb(), &aes_key[..16], None, &block)
        .map_err(io::Error::other)?;
    Ok(id[..16].try_into().expect("AES block"))
}

fn aes(key: &[u8]) -> io::Result<aead::LessSafeKey> {
    aead::UnboundKey::new(&aead::AES_128_GCM, &key[..16])
        .map(aead::LessSafeKey::new)
        .map_err(|_| invalid())
}

fn nonce(bytes: &[u8]) -> aead::Nonce {
    aead::Nonce::assume_unique_for_key(bytes[..12].try_into().expect("96-bit nonce"))
}

fn request(
    id: Uuid,
    security: Security,
    host: &str,
    port: u16,
    timestamp: u64,
    random: &[u8; 45],
) -> io::Result<Vec<u8>> {
    if port == 0 || !crate::valid_host(host) || host.len() > 255 {
        return Err(io::Error::new(
            ErrorKind::InvalidInput,
            "invalid VMess destination",
        ));
    }
    let key = md5(&[&id.as_bytes()[..], b"c48619fe-8f02-49e0-b9e9-edf763e17e21"].concat())?;
    let auth = auth_id(&key, timestamp, &random[33..37])?;
    let salt = &random[37..45];
    let mut body = vec![1];
    body.extend_from_slice(&random[..33]); // IV, key, response verification byte
    body.extend_from_slice(&[1, security as u8, 0, 1]); // plain chunk lengths, no padding, TCP
    body.extend_from_slice(&port.to_be_bytes());
    match host.parse::<IpAddr>() {
        Ok(IpAddr::V4(ip)) => {
            body.push(1);
            body.extend_from_slice(&ip.octets());
        }
        Ok(IpAddr::V6(ip)) => {
            body.push(3);
            body.extend_from_slice(&ip.octets());
        }
        Err(_) => {
            body.extend_from_slice(&[2, host.len() as u8]);
            body.extend_from_slice(host.as_bytes());
        }
    }
    let checksum = body.iter().fold(0x811c9dc5u32, |h, b| {
        (h ^ u32::from(*b)).wrapping_mul(0x01000193)
    });
    body.extend_from_slice(&checksum.to_be_bytes());
    let mut length = (body.len() as u16).to_be_bytes().to_vec();
    let derive = |label: &[u8]| kdf(&key, &[label, &auth, salt]);
    let seal = |buf: &mut Vec<u8>, key_label: &[u8], iv_label: &[u8]| {
        aes(&derive(key_label))?
            .seal_in_place_append_tag(nonce(&derive(iv_label)), aead::Aad::from(auth), buf)
            .map_err(|_| invalid())
    };
    seal(
        &mut length,
        b"VMess Header AEAD Key_Length",
        b"VMess Header AEAD Nonce_Length",
    )?;
    seal(
        &mut body,
        b"VMess Header AEAD Key",
        b"VMess Header AEAD Nonce",
    )?;
    Ok([&auth[..], &length, salt, &body].concat())
}

struct Chunks {
    key: aead::LessSafeKey,
    iv: [u8; 12],
    counter: u32,
}

impl Chunks {
    fn new(security: Security, key: &[u8], iv: &[u8]) -> io::Result<Self> {
        let key = match security {
            Security::Aes => aes(key)?,
            Security::ChaCha => {
                let first = md5(key)?;
                let key = [first, md5(&first)?].concat();
                aead::LessSafeKey::new(
                    aead::UnboundKey::new(&aead::CHACHA20_POLY1305, &key).map_err(|_| invalid())?,
                )
            }
        };
        Ok(Self {
            key,
            iv: iv[..12].try_into().expect("96-bit nonce"),
            counter: 0,
        })
    }

    fn next_nonce(&mut self) -> io::Result<aead::Nonce> {
        // The protocol reserves just two bytes for the sequence number.
        // Close the connection rather than reuse a nonce after 65,536 frames.
        let n = u16::try_from(self.counter)
            .map_err(|_| io::Error::other("VMess chunk limit reached"))?;
        self.counter += 1;
        self.iv[..2].copy_from_slice(&n.to_be_bytes());
        Ok(nonce(&self.iv))
    }

    fn seal(&mut self, data: &[u8], wire: &mut Vec<u8>) -> io::Result<()> {
        let nonce = self.next_nonce()?;
        wire.clear();
        wire.extend_from_slice(&((data.len() + TAG) as u16).to_be_bytes());
        wire.extend_from_slice(data);
        let tag = self
            .key
            .seal_in_place_separate_tag(nonce, aead::Aad::empty(), &mut wire[2..])
            .map_err(|_| invalid())?;
        wire.extend_from_slice(tag.as_ref());
        Ok(())
    }
}

struct Response {
    key: [u8; 16],
    iv: [u8; 16],
    token: u8,
}

impl Response {
    fn open(&self, frame: &mut [u8], length: bool) -> io::Result<()> {
        let (key, iv): (&[u8], &[u8]) = if length {
            (b"AEAD Resp Header Len Key", b"AEAD Resp Header Len IV")
        } else {
            (b"AEAD Resp Header Key", b"AEAD Resp Header IV")
        };
        aes(&kdf(&self.key, &[key]))?
            .open_in_place(nonce(&kdf(&self.iv, &[iv])), aead::Aad::empty(), frame)
            .map_err(|_| invalid())?;
        Ok(())
    }
}

enum Stage {
    HeaderSize,
    Header,
    ChunkSize,
    Chunk,
    Data,
    End,
    Failed,
}

struct Vmess {
    stream: Stream,
    response: Response,
    rx: Chunks,
    tx: Chunks,
    stage: Stage,
    input: Vec<u8>,
    read: usize,
    output: Vec<u8>,
    written: usize,
    shutdown: bool,
}

pub(crate) async fn connect(
    stream: Stream,
    node: &Node,
    host: &str,
    port: u16,
) -> io::Result<Stream> {
    let (id, security) = settings(node)
        .ok_or_else(|| io::Error::new(ErrorKind::Unsupported, "unsupported VMess node"))?;
    let mut random = [0; 45];
    SystemRandom::new()
        .fill(&mut random)
        .map_err(|_| io::Error::other("VMess randomness unavailable"))?;
    let timestamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(io::Error::other)?
        .as_secs();
    let header = request(id, security, host, port, timestamp, &random)?;
    let mut io = Vmess::new(stream, security, &random)?;
    io.stream.write_all(&header).await?;
    io.stream.flush().await?;
    // Servers may wait for the first application bytes before replying.
    Ok(Box::new(io))
}

impl Vmess {
    fn new(stream: Stream, security: Security, random: &[u8; 45]) -> io::Result<Self> {
        let hash = |b: &[u8]| {
            digest::digest(&digest::SHA256, b).as_ref()[..16]
                .try_into()
                .expect("SHA-256")
        };
        let response = Response {
            key: hash(&random[16..32]),
            iv: hash(&random[..16]),
            token: random[32],
        };
        let rx = Chunks::new(security, &response.key, &response.iv)?;
        let tx = Chunks::new(security, &random[16..32], &random[..16])?;
        Ok(Self {
            stream,
            response,
            rx,
            tx,
            stage: Stage::HeaderSize,
            input: vec![0; 2 + TAG],
            read: 0,
            output: Vec::new(),
            written: 0,
            shutdown: false,
        })
    }

    fn advance(&mut self) -> io::Result<()> {
        let stage = std::mem::replace(&mut self.stage, Stage::Failed);
        self.read = 0;
        let (next, len) = match stage {
            Stage::HeaderSize => {
                self.response.open(&mut self.input, true)?;
                let n = u16::from_be_bytes([self.input[0], self.input[1]]) as usize;
                if !(4..=259).contains(&n) {
                    return Err(invalid());
                }
                (Stage::Header, n + TAG)
            }
            Stage::Header => {
                self.response.open(&mut self.input, false)?;
                if self.input[0] != self.response.token
                    || self.input.len() != TAG + 4 + usize::from(self.input[3])
                {
                    return Err(invalid());
                }
                (Stage::ChunkSize, 2)
            }
            Stage::ChunkSize => {
                let n = u16::from_be_bytes([self.input[0], self.input[1]]) as usize;
                if n < TAG {
                    return Err(invalid());
                }
                (Stage::Chunk, n)
            }
            Stage::Chunk => {
                let nonce = self.rx.next_nonce()?;
                let data = self
                    .rx
                    .key
                    .open_in_place(nonce, aead::Aad::empty(), &mut self.input)
                    .map_err(|_| invalid())?;
                (
                    if data.is_empty() {
                        Stage::End
                    } else {
                        Stage::Data
                    },
                    data.len(),
                )
            }
            Stage::Data => (Stage::ChunkSize, 2),
            _ => return Err(invalid()),
        };
        self.stage = next;
        self.input.resize(len, 0);
        Ok(())
    }

    fn drain(&mut self, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        while self.written < self.output.len() {
            let n =
                ready!(Pin::new(&mut self.stream).poll_write(cx, &self.output[self.written..]))?;
            if n == 0 {
                return Poll::Ready(Err(ErrorKind::WriteZero.into()));
            }
            self.written += n;
        }
        Poll::Ready(Ok(()))
    }
}

impl AsyncRead for Vmess {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        out: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        if out.remaining() == 0 {
            return Poll::Ready(Ok(()));
        }
        loop {
            match this.stage {
                Stage::Failed => return Poll::Ready(Err(invalid())),
                Stage::End => return Poll::Ready(Ok(())),
                Stage::Data => {
                    let len = out.remaining().min(this.input.len() - this.read);
                    out.put_slice(&this.input[this.read..this.read + len]);
                    this.read += len;
                    if this.read == this.input.len() {
                        this.advance()?;
                    }
                    return Poll::Ready(Ok(()));
                }
                _ => {}
            }
            let mut buf = ReadBuf::new(&mut this.input[this.read..]);
            ready!(Pin::new(&mut this.stream).poll_read(cx, &mut buf))?;
            if buf.filled().is_empty() {
                if matches!(this.stage, Stage::ChunkSize) && this.read == 0 {
                    this.stage = Stage::End;
                    return Poll::Ready(Ok(()));
                }
                this.stage = Stage::Failed;
                return Poll::Ready(Err(ErrorKind::UnexpectedEof.into()));
            }
            this.read += buf.filled().len();
            if this.read == this.input.len() {
                this.advance()?;
            }
        }
    }
}

impl AsyncWrite for Vmess {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        data: &[u8],
    ) -> Poll<io::Result<usize>> {
        let this = self.get_mut();
        if this.shutdown || matches!(this.stage, Stage::Failed) {
            return Poll::Ready(Err(ErrorKind::BrokenPipe.into()));
        }
        ready!(this.drain(cx))?;
        let n = data.len().min(MAX_PAYLOAD);
        if n > 0 {
            this.tx.seal(&data[..n], &mut this.output)?;
            this.written = 0;
            if let Poll::Ready(Err(err)) = this.drain(cx) {
                return Poll::Ready(Err(err));
            }
        }
        Poll::Ready(Ok(n))
    }
    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        ready!(this.drain(cx))?;
        Pin::new(&mut this.stream).poll_flush(cx)
    }
    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        ready!(this.drain(cx))?;
        if !this.shutdown {
            this.tx.seal(&[], &mut this.output)?;
            this.written = 0;
            this.shutdown = true;
            ready!(this.drain(cx))?;
        }
        Pin::new(&mut this.stream).poll_shutdown(cx)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, duplex};

    const ID: &str = "12345678-1234-4678-9234-567812345678";
    // Independently generated with Python hmac, zlib and cryptography using
    // IV=00..0f, key=10..1f and response byte 20. No live credentials.
    const HEADER: &str =
        "9bdfb1639712b6a6348d0087b8d1af379ecf12afb5ebdc18d0e71f27e8ead4ba28f259cc5e00";
    const AES_RX: &str = "001568cc48dfb6f4991ff32ae8183c05fc12b7578da7c1001662bce1b6311efa5a115f649b1b12b7a3d64b4e1e2c69001089cff455a654c3a7583f7ba973414dba";
    const AES_TX: &str = "0015c76e58df1d1b6686ac14fce9bcc0f768b9c8beb10f0016861a66bb243cffeff9ebb7ae0a022f1c3f79093369d50010e8f7acff2d8276759cb6fcd3bb071318";
    const CHACHA_RX: &str = "0015e647892a5480e5794b52443c5624ccee0a1dcae43d0016db187dd8c31a744704f8f93e2c0eb370821192a7840e0010db2be928b5a9247d7c9b240bce8d0a97";
    const CHACHA_TX: &str = "00158aa8b3dd9185f30769fd06639baa587ae610a3c4d500160209d91b0466d18bd8ba7b5f0d4b0f282f261f45de06001072f04bc19d759d4c4fb09054759b05eb";

    fn hex(s: &str) -> Vec<u8> {
        (0..s.len())
            .step_by(2)
            .map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap())
            .collect()
    }

    fn random() -> [u8; 45] {
        std::array::from_fn(|i| i as u8)
    }

    #[test]
    fn v2fly_kdf_vector_and_aead_header() {
        // v2fly/v2ray-core proxy/vmess/aead/kdf_test.go
        let key = kdf(
            b"Demo Key for KDF Value Test",
            &[
                b"Demo Path for KDF Value Test",
                b"Demo Path for KDF Value Test2",
                b"Demo Path for KDF Value Test3",
            ],
        );
        assert_eq!(
            key.as_slice(),
            hex("53e9d7e1bd7bd25022b71ead07d8a596efc8a845c7888652fd684b4903dc8892")
        );
        let header = request(
            Uuid::parse_str(ID).unwrap(),
            Security::Aes,
            "example.org",
            443,
            1700000000,
            &random(),
        )
        .unwrap();
        assert_eq!(
            header,
            hex(concat!(
                "4476e73a13071860ecc17a28bc87ae46d22ec28042dbd604c1e854e4452f9a42",
                "82d525262728292a2b2c894f740f575d958c68198c931c04ecd0bd9a2628bd2c",
                "f878878d2d488ded3fd112a347f9c7b671bf72dce5dab7b3970e4754568310cd",
                "9b668ae7b0c9ae924ad5564795006cde4ef2bd"
            ))
        );
    }

    #[tokio::test]
    async fn fragmented_authenticated_streams_and_shutdown() {
        for (cipher, tx, rx) in [
            (Security::Aes, AES_TX, AES_RX),
            (Security::ChaCha, CHACHA_TX, CHACHA_RX),
        ] {
            let (local, mut peer) = duplex(3);
            let mut io = Vmess::new(Box::new(local), cipher, &random()).unwrap();
            let server = async {
                let mut buf = Vec::new();
                peer.read_to_end(&mut buf).await.unwrap();
                assert_eq!(buf, hex(tx));
                peer.write_all(&hex(HEADER)).await.unwrap();
                peer.write_all(&hex(rx)).await.unwrap();
            };
            let client = async {
                io.write_all(b"hello").await.unwrap();
                io.write_all(b"world!").await.unwrap();
                io.shutdown().await.unwrap();
                io.shutdown().await.unwrap();
                let mut buf = [0; 11];
                for byte in &mut buf {
                    *byte = io.read_u8().await.unwrap();
                }
                assert_eq!(&buf, b"helloworld!");
                assert_eq!(io.read(&mut buf).await.unwrap(), 0);
            };
            tokio::time::timeout(std::time::Duration::from_secs(2), async {
                tokio::join!(client, server);
            })
            .await
            .unwrap();
        }
    }

    #[tokio::test]
    async fn failed_authentication_never_releases_plaintext() {
        for i in [0, 18, 40] {
            let (local, mut peer) = duplex(256);
            let mut io = Vmess::new(Box::new(local), Security::Aes, &random()).unwrap();
            let mut data = [hex(HEADER), hex(AES_RX)].concat();
            data[i] ^= 1;
            peer.write_all(&data).await.unwrap();
            drop(peer);
            let mut out = Vec::new();
            assert_eq!(
                io.read_to_end(&mut out).await.unwrap_err().kind(),
                ErrorKind::InvalidData
            );
            assert!(out.is_empty());
            assert!(io.read_u8().await.is_err());
            assert!(io.write_all(b"no").await.is_err());
        }
    }

    #[tokio::test]
    async fn unsupported_modes_rejected_and_transport_drops_with_client() {
        let mut node = Node {
            kind: "vmess".into(),
            ..Default::default()
        };
        node.options.insert("uuid".into(), ID.into());
        assert!(supports(&node));
        for (k, v) in [
            ("uuid", "bad"),
            ("alterId", "1"),
            ("network", "grpc"),
            ("cipher", "none"),
            ("flow", "xtls-rprx-vision"),
        ] {
            let mut invalid = node.clone();
            invalid.options.insert(k.into(), v.into());
            assert!(!supports(&invalid));
        }
        let (local, mut peer) = duplex(512);
        let io = connect(Box::new(local), &node, "2001:db8::1", 443)
            .await
            .unwrap();
        drop(io);
        let mut wire = Vec::new();
        peer.read_to_end(&mut wire).await.unwrap();
        assert_eq!(wire.len(), 16 + 18 + 8 + 40 + 1 + 16 + 4 + TAG);
    }

    #[test]
    fn no_nonce_reuse_at_counter_limit() {
        let mut tx = Chunks::new(Security::Aes, &[1; 16], &[2; 16]).unwrap();
        tx.counter = u16::MAX.into();
        assert!(tx.next_nonce().is_ok());
        assert!(tx.next_nonce().is_err());
    }
}
