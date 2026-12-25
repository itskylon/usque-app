use boring::{
    asn1::Asn1Time,
    bn::BigNum,
    hash::MessageDigest,
    nid::Nid,
    pkey::PKey,
    rsa::Rsa,
    x509::{X509, X509Name, extension::SubjectAlternativeName},
};
use rustls::pki_types::{CertificateDer, PrivatePkcs1KeyDer};
use rustls::{ClientConfig, RootCertStore};
use std::sync::{Arc, LazyLock};
use tokio_rustls::{TlsAcceptor, TlsConnector};
// Issue a test-only cert so both hostname and trust verification stay on.
pub(crate) static TEST_TLS: LazyLock<(TlsConnector, TlsAcceptor)> = LazyLock::new(|| {
    let rsa = Rsa::generate(2048).unwrap();
    let key = PrivatePkcs1KeyDer::from(rsa.private_key_to_der().unwrap());
    let pkey = PKey::from_rsa(rsa).unwrap();
    let mut name = X509Name::builder().unwrap();
    name.append_entry_by_nid(Nid::COMMONNAME, "proxy.test")
        .unwrap();
    let name = name.build();
    let mut cert = X509::builder().unwrap();
    cert.set_version(2).unwrap();
    cert.set_subject_name(&name).unwrap();
    cert.set_issuer_name(&name).unwrap();
    cert.set_pubkey(&pkey).unwrap();
    cert.set_serial_number(&BigNum::from_u32(1).unwrap().to_asn1_integer().unwrap())
        .unwrap();
    cert.set_not_before(&Asn1Time::days_from_now(0).unwrap())
        .unwrap();
    cert.set_not_after(&Asn1Time::days_from_now(1).unwrap())
        .unwrap();
    let san = SubjectAlternativeName::new()
        .dns("proxy.test")
        .build(&cert.x509v3_context(None, None))
        .unwrap();
    cert.append_extension(san).unwrap();
    cert.sign(&pkey, MessageDigest::sha256()).unwrap();
    let der = CertificateDer::from(cert.build().to_der().unwrap());
    let mut roots = RootCertStore::empty();
    roots.add(der.clone()).unwrap();
    let cfg = rustls::ServerConfig::builder()
        .with_no_client_auth()
        .with_single_cert(vec![der], key.into())
        .unwrap();
    let client = ClientConfig::builder_with_protocol_versions(&[&rustls::version::TLS13])
        .with_root_certificates(roots)
        .with_no_client_auth();
    (
        TlsConnector::from(Arc::new(client)),
        TlsAcceptor::from(Arc::new(cfg)),
    )
});
