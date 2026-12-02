//! Both kernel-facing links and the pinned mTLS peer link use real TCP sockets.
//! The USB controller and exported device are protocol fixtures.
use rd_usbip::{
    mount::{Mapping, MountManager, Session, State},
    urb::{Direction, Transfer, Urb},
    wire::{BusId, Device, ListedDevice, Management},
};
use std::{net::SocketAddr, sync::Arc, time::Duration};
use tokio::{
    io::AsyncReadExt,
    net::{TcpListener, TcpStream},
    task::JoinHandle,
};
use tokio_rustls::{
    client,
    rustls::{
        pki_types::{PrivatePkcs8KeyDer, ServerName},
        server::WebPkiClientVerifier,
        ClientConfig, RootCertStore, ServerConfig,
    },
    server, TlsAcceptor, TlsConnector,
};

async fn tcp() -> (TcpStream, TcpStream) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let (a, b) = tokio::join!(
        TcpStream::connect(listener.local_addr().unwrap()),
        listener.accept()
    );
    (a.unwrap(), b.unwrap().0)
}
async fn tls() -> (client::TlsStream<TcpStream>, server::TlsStream<TcpStream>) {
    let generate = |name: &str| {
        let identity = rcgen::generate_simple_self_signed(vec![name.into()]).unwrap();
        (
            identity.cert.der().clone(),
            PrivatePkcs8KeyDer::from(identity.signing_key.serialize_der()).into(),
        )
    };
    let (server_cert, server_key) = generate("localhost");
    let (client_cert, client_key) = generate("test-client");
    let mut server_roots = RootCertStore::empty();
    server_roots.add(server_cert.clone()).unwrap();
    let mut client_roots = RootCertStore::empty();
    client_roots.add(client_cert.clone()).unwrap();
    let client = ClientConfig::builder()
        .with_root_certificates(server_roots)
        .with_client_auth_cert(vec![client_cert], client_key)
        .unwrap();
    let server = ServerConfig::builder()
        .with_client_cert_verifier(
            WebPkiClientVerifier::builder(Arc::new(client_roots))
                .build()
                .unwrap(),
        )
        .with_single_cert(vec![server_cert], server_key)
        .unwrap();
    let (c, s) = tcp().await;
    let connector = TlsConnector::from(Arc::new(client));
    let acceptor = TlsAcceptor::from(Arc::new(server));
    let (c, s) = tokio::join!(
        connector.connect(ServerName::try_from("localhost").unwrap(), c),
        acceptor.accept(s)
    );
    (c.unwrap(), s.unwrap())
}

struct Bridge {
    driver: TcpStream,
    imp: JoinHandle<std::io::Result<()>>,
    exp: JoinHandle<std::io::Result<()>>,
}
async fn bridge(importer: Arc<Session>, exporter: Arc<Session>, daemon: SocketAddr) -> Bridge {
    let (c, s) = tls().await;
    let (driver, local) = tcp().await;
    Bridge {
        driver,
        imp: tokio::spawn(async move { importer.import(local, c).await }),
        exp: tokio::spawn(async move { exporter.export(s, daemon).await }),
    }
}
fn device(id: &BusId) -> Device {
    Device {
        bus_id: id.clone(),
        path: b"/usb/test".to_vec(),
        bus_num: 1,
        dev_num: 5,
        speed: 3,
        vendor: 0x5555,
        product: 1,
        bcd_device: 1,
        class: 0,
        subclass: 0,
        protocol: 0,
        configuration: 1,
        configurations: 1,
        interfaces: 0,
    }
}
fn submit(seq: u32, transfer: Transfer, bytes: Vec<u8>) -> Urb {
    Urb::Submit {
        seq,
        transfer,
        flags: 0,
        start_frame: 0,
        interval: 0,
        setup: [0; 8],
        device_id: 0x10005,
        endpoint: 2,
        data: bytes,
        iso: None,
    }
}
fn returned(seq: u32, transfer: Transfer, bytes: Vec<u8>) -> Urb {
    Urb::Returned {
        seq,
        transfer,
        status: 0,
        actual: transfer.length,
        start_frame: 0,
        error_count: 0,
        data: bytes,
        iso: None,
    }
}
async fn roundtrip(importer: Arc<Session>, exporter: Arc<Session>, id: BusId, detach: bool) {
    let service = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = service.local_addr().unwrap();
    let dev = device(&id);
    let len = 128 * 1024;
    let out = Transfer {
        direction: Direction::Out,
        length: len,
    };
    let inp = Transfer {
        direction: Direction::In,
        length: len,
    };
    let payload = (0..len).map(|i| (i % 251) as u8).collect::<Vec<_>>();
    let data = payload.clone();
    let listed = dev.clone();
    let physical = tokio::spawn(async move {
        let (mut sock, _) = service.accept().await.unwrap();
        assert_eq!(Management::read(&mut sock).await.unwrap(), Management::List);
        let hidden = device(&"9-9".parse().unwrap());
        Management::Devices(
            [listed.clone(), hidden]
                .map(|device| ListedDevice {
                    device,
                    interfaces: vec![],
                })
                .into(),
        )
        .write(&mut sock)
        .await
        .unwrap();
        drop(sock);
        let (mut sock, _) = service.accept().await.unwrap();
        assert_eq!(
            Management::read(&mut sock).await.unwrap(),
            Management::Import(listed.bus_id.clone())
        );
        Management::Imported(listed).write(&mut sock).await.unwrap();
        assert_eq!(
            Urb::read(&mut sock, |_| None).await.unwrap(),
            submit(1, out, data.clone())
        );
        assert_eq!(
            Urb::read(&mut sock, |_| None).await.unwrap(),
            submit(2, inp, vec![])
        );
        returned(2, inp, data).write(&mut sock).await.unwrap();
        returned(1, out, vec![]).write(&mut sock).await.unwrap();
        assert_eq!(
            Urb::read(&mut sock, |_| None).await.unwrap(),
            submit(3, inp, vec![])
        );
        assert_eq!(
            Urb::read(&mut sock, |_| None).await.unwrap(),
            Urb::Unlink {
                seq: 4,
                device_id: 0x10005,
                target: 3
            }
        );
        Urb::Unlinked {
            seq: 4,
            status: -104,
        }
        .write(&mut sock)
        .await
        .unwrap();
        let mut byte = [0];
        assert_eq!(sock.read(&mut byte).await.unwrap(), 0);
    });
    let mut list = bridge(importer.clone(), exporter.clone(), addr).await;
    Management::List.write(&mut list.driver).await.unwrap();
    assert_eq!(
        Management::read(&mut list.driver).await.unwrap(),
        Management::Devices(vec![ListedDevice {
            device: dev.clone(),
            interfaces: vec![]
        }])
    );
    list.imp.await.unwrap().unwrap();
    list.exp.await.unwrap().unwrap();
    let mut conn = bridge(importer.clone(), exporter.clone(), addr).await;
    Management::Import(id.clone())
        .write(&mut conn.driver)
        .await
        .unwrap();
    assert_eq!(
        Management::read(&mut conn.driver).await.unwrap(),
        Management::Imported(dev)
    );
    assert!(importer.mounts().iter().any(|m| m.bus_id == id
        && m.state == State::Attached
        && m.direction == Mapping::RemoteToLocal));
    assert!(exporter.mounts().iter().any(|m| m.bus_id == id
        && m.state == State::Attached
        && m.direction == Mapping::LocalToRemote));
    submit(1, out, payload.clone())
        .write(&mut conn.driver)
        .await
        .unwrap();
    submit(2, inp, vec![])
        .write(&mut conn.driver)
        .await
        .unwrap();
    assert_eq!(
        Urb::read(&mut conn.driver, |s| (s == 2).then_some(inp))
            .await
            .unwrap(),
        returned(2, inp, payload)
    );
    assert_eq!(
        Urb::read(&mut conn.driver, |s| (s == 1).then_some(out))
            .await
            .unwrap(),
        returned(1, out, vec![])
    );
    submit(3, inp, vec![])
        .write(&mut conn.driver)
        .await
        .unwrap();
    Urb::Unlink {
        seq: 4,
        device_id: 0x10005,
        target: 3,
    }
    .write(&mut conn.driver)
    .await
    .unwrap();
    assert_eq!(
        Urb::read(&mut conn.driver, |_| None).await.unwrap(),
        Urb::Unlinked {
            seq: 4,
            status: -104
        }
    );
    // Duplicate imports are rejected without acquiring a second controller or leaking its state.
    let (mut duplicate, local) = tcp().await;
    let (peer, _peer_end) = tokio::io::duplex(128);
    let owner = importer.clone();
    let task = tokio::spawn(async move { owner.import(local, peer).await });
    Management::Import(id.clone())
        .write(&mut duplicate)
        .await
        .unwrap();
    assert_eq!(
        Management::read(&mut duplicate).await.unwrap(),
        Management::ImportError(1)
    );
    task.await.unwrap().unwrap();
    if detach {
        assert!(exporter.detach(Mapping::LocalToRemote, &id));
    } else {
        drop(conn.driver);
    }
    // A raw TLS truncation may surface as UnexpectedEof on the opposite endpoint.
    for task in [conn.imp, conn.exp] {
        if let Err(e) = task.await.unwrap() {
            assert_eq!(e.kind(), std::io::ErrorKind::UnexpectedEof);
        }
    }
    physical.await.unwrap();
    assert!(importer.mounts().iter().all(|m| m.bus_id != id));
    assert!(exporter.mounts().iter().all(|m| m.bus_id != id));
}
#[tokio::test]
async fn encrypted_simultaneous_bidirectional_mounts_and_cleanup() {
    tokio::time::timeout(Duration::from_secs(15), async {
        let a: BusId = "1-2.3".parse().unwrap();
        let b: BusId = "2-4".parse().unwrap();
        let alice = Arc::new(MountManager::default().open_session([a.clone()], [b.clone()]));
        let bob = Arc::new(MountManager::default().open_session([b.clone()], [a.clone()]));
        tokio::join!(
            roundtrip(alice.clone(), bob.clone(), b, true),
            roundtrip(bob.clone(), alice.clone(), a, false)
        );
        assert!(alice.mounts().is_empty() && bob.mounts().is_empty());
    })
    .await
    .unwrap();
}
#[tokio::test]
async fn denied_before_daemon_access_and_disconnect_pending_header() {
    let (mut client, server) = tcp().await;
    let peer = Arc::new(MountManager::default().open_session([], []));
    let closed: SocketAddr = "127.0.0.1:0".parse().unwrap();
    let handle = peer.clone();
    let job = tokio::spawn(async move { handle.export(server, closed).await });
    Management::Import("2-9".parse().unwrap())
        .write(&mut client)
        .await
        .unwrap();
    assert_eq!(
        Management::read(&mut client).await.unwrap(),
        Management::ImportError(1)
    );
    job.await.unwrap().unwrap();
    let (_, pending) = tokio::io::duplex(40);
    peer.disconnect();
    peer.export(pending, closed).await.unwrap();
    let (_, bad) = tokio::io::duplex(40);
    assert!(peer
        .export(bad, "192.0.2.1:3240".parse().unwrap())
        .await
        .is_err());
}

#[tokio::test]
async fn one_mtls_link_supports_simultaneous_native_import_and_export() {
    use rd_usbip::link::{serve, Mode};
    async fn listener() -> TcpListener {
        TcpListener::bind("127.0.0.1:0").await.unwrap()
    }
    async fn usbipd(listen: TcpListener, id: BusId) {
        let (mut sock, _) = listen.accept().await.unwrap();
        assert_eq!(
            Management::read(&mut sock).await.unwrap(),
            Management::Import(id.clone())
        );
        Management::Imported(device(&id))
            .write(&mut sock)
            .await
            .unwrap();
        let transfer = Transfer {
            direction: Direction::In,
            length: 5,
        };
        assert_eq!(
            Urb::read(&mut sock, |_| None).await.unwrap(),
            submit(9, transfer, vec![])
        );
        returned(9, transfer, b"hello".to_vec())
            .write(&mut sock)
            .await
            .unwrap();
        let mut end = [0];
        assert_eq!(sock.read(&mut end).await.unwrap(), 0);
    }
    async fn driver(addr: SocketAddr, id: &BusId) -> TcpStream {
        let mut sock = TcpStream::connect(addr).await.unwrap();
        Management::Import(id.clone())
            .write(&mut sock)
            .await
            .unwrap();
        assert_eq!(
            Management::read(&mut sock).await.unwrap(),
            Management::Imported(device(id))
        );
        let transfer = Transfer {
            direction: Direction::In,
            length: 5,
        };
        submit(9, transfer, vec![]).write(&mut sock).await.unwrap();
        assert_eq!(
            Urb::read(&mut sock, |s| (s == 9).then_some(transfer))
                .await
                .unwrap(),
            returned(9, transfer, b"hello".to_vec())
        );
        sock
    }
    tokio::time::timeout(Duration::from_secs(10), async {
        let id_a: BusId = "1-5".parse().unwrap();
        let id_b: BusId = "3-4".parse().unwrap();
        let a = Arc::new(MountManager::default().open_session([id_a.clone()], [id_b.clone()]));
        let b = Arc::new(MountManager::default().open_session([id_b.clone()], [id_a.clone()]));
        let (local_a, local_b, daemon_a, daemon_b) =
            tokio::join!(listener(), listener(), listener(), listener());
        let addr_a = local_a.local_addr().unwrap();
        let addr_b = local_b.local_addr().unwrap();
        let (client, server) = tls().await;
        let run_a = tokio::spawn(serve(
            a.clone(),
            client,
            Mode::Client,
            local_a,
            daemon_a.local_addr().unwrap(),
            |_| {},
        ));
        let run_b = tokio::spawn(serve(
            b.clone(),
            server,
            Mode::Server,
            local_b,
            daemon_b.local_addr().unwrap(),
            |_| {},
        ));
        let phy_a = tokio::spawn(usbipd(daemon_a, id_a.clone()));
        let phy_b = tokio::spawn(usbipd(daemon_b, id_b.clone()));
        let (mut d_a, mut d_b) = tokio::join!(driver(addr_a, &id_b), driver(addr_b, &id_a));
        assert_eq!(a.mounts().len(), 2);
        assert_eq!(b.mounts().len(), 2);
        a.disconnect();
        run_a.await.unwrap().unwrap();
        let _closed = run_b.await.unwrap();
        assert_eq!(d_a.read(&mut [0]).await.unwrap(), 0);
        assert_eq!(d_b.read(&mut [0]).await.unwrap(), 0);
        phy_a.await.unwrap();
        phy_b.await.unwrap();
        assert!(a.mounts().is_empty() && b.mounts().is_empty());
    })
    .await
    .unwrap();
}
