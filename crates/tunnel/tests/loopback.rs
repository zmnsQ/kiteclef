use rd_tunnel::{Tunnel, CHANNEL};
use sha2::{Digest, Sha256};
use std::{io, net::SocketAddr, sync::Arc, time::Duration};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::time::timeout;
use tokio_rustls::rustls::{
    pki_types::PrivatePkcs8KeyDer, server::WebPkiClientVerifier, ClientConfig, RootCertStore,
    ServerConfig,
};
use tokio_rustls::{TlsAcceptor, TlsConnector, TlsStream};

fn local() -> SocketAddr {
    ([127, 0, 0, 1], 0).into()
}

struct Peers {
    client: TlsStream<TcpStream>,
    server: TlsStream<TcpStream>,
    client_pin: [u8; 32],
    server_pin: [u8; 32],
}

async fn paired_tls(alpn: &[u8]) -> Peers {
    let server_identity = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
    let client_identity = rcgen::generate_simple_self_signed(vec!["client".into()]).unwrap();
    let server_cert = server_identity.cert.der().clone();
    let client_cert = client_identity.cert.der().clone();
    let server_pin = Sha256::digest(&server_cert).into();
    let client_pin = Sha256::digest(&client_cert).into();
    let mut server_roots = RootCertStore::empty();
    server_roots.add(server_cert.clone()).unwrap();
    let mut client_roots = RootCertStore::empty();
    client_roots.add(client_cert.clone()).unwrap();
    let client_verifier = WebPkiClientVerifier::builder(Arc::new(client_roots))
        .build()
        .unwrap();
    let mut server = ServerConfig::builder()
        .with_client_cert_verifier(client_verifier)
        .with_single_cert(
            vec![server_cert],
            PrivatePkcs8KeyDer::from(server_identity.signing_key.serialize_der()).into(),
        )
        .unwrap();
    let mut client = ClientConfig::builder()
        .with_root_certificates(server_roots)
        .with_client_auth_cert(
            vec![client_cert],
            PrivatePkcs8KeyDer::from(client_identity.signing_key.serialize_der()).into(),
        )
        .unwrap();
    server.alpn_protocols = vec![alpn.to_vec()];
    client.alpn_protocols = vec![alpn.to_vec()];
    let accept = TlsAcceptor::from(Arc::new(server));
    let connect = TlsConnector::from(Arc::new(client));
    let listener = TcpListener::bind(local()).await.unwrap();
    let (client, server) = tokio::join!(
        async {
            let tcp = TcpStream::connect(listener.local_addr().unwrap())
                .await
                .unwrap();
            tcp.set_nodelay(true).unwrap();
            connect
                .connect("localhost".try_into().unwrap(), tcp)
                .await
                .unwrap()
        },
        async {
            let tcp = listener.accept().await.unwrap().0;
            tcp.set_nodelay(true).unwrap();
            accept.accept(tcp).await.unwrap()
        }
    );
    Peers {
        server: server.into(),
        client: client.into(),
        server_pin,
        client_pin,
    }
}

async fn tunnels() -> (Tunnel, Tunnel) {
    let p = paired_tls(CHANNEL.as_bytes()).await;
    (
        Tunnel::from_tls(p.client, p.server_pin).unwrap(),
        Tunnel::from_tls(p.server, p.client_pin).unwrap(),
    )
}

#[tokio::test]
async fn rejects_wrong_paired_identity_or_channel() {
    let p = paired_tls(CHANNEL.as_bytes()).await;
    assert!(
        matches!(Tunnel::from_tls(p.client, p.client_pin), Err(e) if e.kind() == io::ErrorKind::PermissionDenied)
    );
    let p = paired_tls(b"other").await;
    assert!(
        matches!(Tunnel::from_tls(p.server, p.client_pin), Err(e) if e.kind() == io::ErrorKind::PermissionDenied)
    );
}

// Service waits for the TCP request's FIN before replying, then returns the
// complete transformed payload. A relay that drops both halves on EOF will fail.
async fn service(connections: usize) -> SocketAddr {
    let listener = TcpListener::bind(local()).await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move {
        for _ in 0..connections {
            let (mut tcp, _) = listener.accept().await.unwrap();
            tokio::spawn(async move {
                let mut bytes = Vec::new();
                tcp.read_to_end(&mut bytes).await.unwrap();
                bytes.reverse();
                tcp.write_all(&bytes).await.unwrap();
                tcp.shutdown().await.unwrap();
            });
        }
    });
    addr
}

async fn verify(addr: SocketAddr, len: usize, seed: usize) {
    let mut bytes = (0..len)
        .map(|i| ((i * 37 + seed) % 251) as u8)
        .collect::<Vec<_>>();
    let mut tcp = TcpStream::connect(addr).await.unwrap();
    tcp.write_all(&bytes).await.unwrap();
    tcp.shutdown().await.unwrap();
    bytes.reverse();
    let mut output = Vec::new();
    tcp.read_to_end(&mut output).await.unwrap();
    assert_eq!(output.len(), len);
    assert_eq!(Sha256::digest(output), Sha256::digest(bytes));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 3)]
async fn both_peers_forward_concurrent_large_payloads_on_one_tls_connection() {
    timeout(Duration::from_secs(25), async {
        let (left, right) = tunnels().await;
        let left_target = left.allow_target(5, service(1).await).unwrap();
        let right_target = right.allow_target(9, service(2).await).unwrap();
        let left_rule = left.listen(9, local()).await.unwrap();
        let right_rule = right.listen(5, local()).await.unwrap();
        let n = 2 * 1024 * 1024 + 7;
        tokio::join!(
            verify(left_rule.address(), n, 3),
            verify(left_rule.address(), n + 1, 5),
            verify(right_rule.address(), n + 2, 11)
        );
        for (rule, total, connections) in [
            (&left_rule, 2 * n + 1, 2),
            (&right_target, 2 * n + 1, 2),
            (&right_rule, n + 2, 1),
            (&left_target, n + 2, 1),
        ] {
            let s = rule.stats();
            assert_eq!(s.connections, connections);
            assert_eq!(s.errors, 0);
            assert_eq!((s.downloaded, s.uploaded), (total as u64, total as u64));
        }
        left.shutdown().await;
        right.disconnected().await;
        right.shutdown().await;
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn stop_revokes_active_rule_and_unregistered_id_cannot_open_a_destination() {
    let (left, right, addr) = timeout(Duration::from_secs(10), async {
        let (left, right) = tunnels().await;
        let target = TcpListener::bind(local()).await.unwrap();
        let rule = left.listen(77, local()).await.unwrap();
        let addr = rule.address();
        let mut denied = TcpStream::connect(addr).await.unwrap();
        assert_eq!(denied.read(&mut [0]).await.unwrap(), 0);
        assert_eq!(rule.stats().errors, 1);
        let allow = right.allow_target(77, target.local_addr().unwrap()).unwrap();
        assert!(matches!(right.allow_target(77, local()), Err(e) if e.kind() == io::ErrorKind::AlreadyExists));
        let mut client = TcpStream::connect(addr).await.unwrap();
        client.write_all(b"live").await.unwrap();
        let (mut service, _) = target.accept().await.unwrap();
        let mut bytes = [0; 4];
        service.read_exact(&mut bytes).await.unwrap();
        assert_eq!(&bytes, b"live");
        assert_eq!(allow.stats().active, 1);
        assert_eq!(rule.stats().uploaded, 4);
        allow.stop().await;
        assert_eq!(service.read(&mut [0; 1]).await.unwrap(), 0);
        assert!(matches!(client.read(&mut [0; 1]).await, Ok(0) | Err(_)));
        rule.stop().await;
        (left, right, addr)
    }).await.expect("revoking the live mapping timed out");

    assert_connection_refused(addr).await;
    timeout(Duration::from_secs(10), async {
        let new_rule = left.listen(77, addr).await.unwrap();
        right.shutdown().await;
        left.disconnected().await;
        new_rule.stop().await;
    })
    .await
    .expect("rebinding and disconnecting the peer timed out");
    assert_connection_refused(addr).await;
}

async fn assert_connection_refused(addr: SocketAddr) {
    // Windows retries even a refused loopback connection before reporting it.
    // Give each kernel probe its own budget, independently of protocol teardown.
    let error = timeout(Duration::from_secs(30), TcpStream::connect(addr))
        .await
        .expect("stopped listener did not return a connection result")
        .expect_err("stopped listener accepted a connection");
    assert_eq!(error.kind(), io::ErrorKind::ConnectionRefused);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn slow_stream_does_not_block_independent_stream() {
    timeout(Duration::from_secs(10), async {
        let (left, right) = tunnels().await;
        let blocked = TcpListener::bind(local()).await.unwrap();
        let _a = right
            .allow_target(1, blocked.local_addr().unwrap())
            .unwrap();
        let _b = right.allow_target(2, service(1).await).unwrap();
        let block_rule = left.listen(1, local()).await.unwrap();
        let echo_rule = left.listen(2, local()).await.unwrap();
        let mut tcp = TcpStream::connect(block_rule.address()).await.unwrap();
        let writer = tokio::spawn(async move {
            let chunk = [42; 65536];
            for _ in 0..2048 {
                tcp.write_all(&chunk).await?;
            }
            tcp.shutdown().await
        });
        let (_unread, _) = blocked.accept().await.unwrap();
        verify(echo_rule.address(), 1024 * 1024, 9).await;
        assert!(!writer.is_finished());
        block_rule.stop().await;
        assert!(writer.await.unwrap().is_err());
    })
    .await
    .unwrap();
}
