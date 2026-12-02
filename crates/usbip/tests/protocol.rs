use rd_usbip::{
    urb::{Direction, IsoPacket, Transfer, Urb, MAX_TRANSFER},
    wire::{Device, ListedDevice, Management},
};

fn device() -> Device {
    Device {
        path: b"/sys/device".to_vec(),
        bus_id: "2-4".parse().unwrap(),
        bus_num: 2,
        dev_num: 4,
        speed: 3,
        vendor: 0x1234,
        product: 0x5678,
        bcd_device: 0x0102,
        class: 0,
        subclass: 0,
        protocol: 1,
        configuration: 1,
        configurations: 1,
        interfaces: 1,
    }
}

#[tokio::test]
async fn management_golden_sizes_offsets_errors_and_fragmentation() {
    assert_eq!(
        Management::List.encode().unwrap(),
        [1, 17, 128, 5, 0, 0, 0, 0]
    );
    let dev = device();
    let import = Management::Import(dev.bus_id.clone()).encode().unwrap();
    assert_eq!(import.len(), 40);
    assert_eq!(
        &import[..12],
        &[1, 17, 128, 3, 0, 0, 0, 0, b'2', b'-', b'4', 0]
    );
    let listed = Management::Devices(vec![ListedDevice {
        device: dev.clone(),
        interfaces: vec![[3, 1, 1]],
    }]);
    let list = listed.encode().unwrap();
    assert_eq!(list.len(), 328);
    assert_eq!(&list[12 + 256..12 + 260], b"2-4\0");
    assert_eq!(&list[312..318], &[0x12, 0x34, 0x56, 0x78, 1, 2]);
    assert_eq!(&list[324..], &[3, 1, 1, 0]);
    let imported = Management::Imported(dev).encode().unwrap();
    assert_eq!(imported.len(), 320);
    assert_eq!(imported[319], 1);
    use tokio::io::AsyncWriteExt;
    let (mut w, mut r) = tokio::io::duplex(2);
    let write = async {
        for byte in list {
            w.write_all(&[byte]).await.unwrap();
        }
    };
    let (decoded, _) = tokio::join!(Management::read(&mut r), write);
    assert_eq!(decoded.unwrap(), listed);
    for msg in [Management::ImportError(2), Management::ListError(5)] {
        let bytes = msg.encode().unwrap();
        assert_eq!(bytes.len(), 8);
        assert_eq!(Management::read(&mut bytes.as_slice()).await.unwrap(), msg);
    }
}
#[tokio::test]
async fn bad_management_inputs() {
    for data in [
        &[1, 16, 128, 5, 0, 0, 0, 0][..],
        &[1, 17, 128, 5, 0, 0, 0, 2],
        &[1, 17, 0, 5, 0, 0, 0, 0, 255, 255, 255, 255],
    ] {
        assert!(Management::read(&mut &*data).await.is_err());
    }
    let mut bad_id = vec![1, 17, 128, 3, 0, 0, 0, 0];
    bad_id.extend([b'1'; 32]);
    assert!(Management::read(&mut bad_id.as_slice()).await.is_err());
    assert!(Management::Devices(vec![ListedDevice {
        device: device(),
        interfaces: vec![]
    }])
    .encode()
    .is_err());
    assert!(
        Management::read(&mut &Management::Imported(device()).encode().unwrap()[..319])
            .await
            .is_err()
    );
}
fn submit(transfer: Transfer, data: Vec<u8>) -> Urb {
    Urb::Submit {
        seq: 0x12345678,
        device_id: 0x00020004,
        endpoint: 1,
        transfer,
        flags: 0x200,
        start_frame: -1,
        interval: 4,
        setup: [0; 8],
        data,
        iso: Some(Vec::new()),
    }
}
#[tokio::test]
async fn urb_header_golden_and_reply_direction_from_request() {
    let x = Transfer {
        direction: Direction::In,
        length: 64,
    };
    let request = submit(x, vec![]);
    let bytes = request.encode().unwrap();
    let expected: [u32; 12] = [
        1,
        0x12345678,
        0x00020004,
        1,
        1,
        0x200,
        64,
        u32::MAX,
        0,
        4,
        0,
        0,
    ];
    assert_eq!(
        bytes,
        expected
            .iter()
            .flat_map(|v| v.to_be_bytes())
            .collect::<Vec<_>>()
    );
    assert_eq!(
        Urb::read(&mut bytes.as_slice(), |_| None).await.unwrap(),
        request
    );
    let ret = Urb::Returned {
        seq: 4,
        transfer: x,
        status: 0,
        actual: 3,
        start_frame: 0,
        error_count: 0,
        data: vec![8, 9, 7],
        iso: None,
    };
    let rb = ret.encode().unwrap();
    assert_eq!(&rb[8..20], &[0; 12]);
    assert_eq!(&rb[32..36], &[255; 4]);
    assert_eq!(&rb[48..], &[8, 9, 7]);
    assert_eq!(
        Urb::read(&mut rb.as_slice(), |seq| (seq == 4).then_some(x))
            .await
            .unwrap(),
        ret
    );
    assert!(Urb::read(&mut rb.as_slice(), |_| None).await.is_err());
    for msg in [
        Urb::Unlink {
            seq: 1,
            device_id: 3,
            target: 7,
        },
        Urb::Unlinked {
            seq: 1,
            status: -104,
        },
    ] {
        let b = msg.encode().unwrap();
        assert_eq!(b.len(), 48);
        assert_eq!(&b[24..], &[0; 24]);
        assert_eq!(Urb::read(&mut b.as_slice(), |_| None).await.unwrap(), msg);
    }
}
#[tokio::test]
async fn iso_payload_and_malformed_lengths() {
    let transfer = Transfer {
        direction: Direction::Out,
        length: 32,
    };
    let mut iso = submit(transfer, vec![1; 32]);
    if let Urb::Submit { iso: packets, .. } = &mut iso {
        *packets = Some(vec![IsoPacket {
            offset: 8,
            length: 12,
            actual: 0,
            status: 0,
        }]);
    }
    let bytes = iso.encode().unwrap();
    assert_eq!(bytes.len(), 96);
    assert_eq!(&bytes[80..88], &[0, 0, 0, 8, 0, 0, 0, 12]);
    assert_eq!(
        Urb::read(&mut bytes.as_slice(), |_| None).await.unwrap(),
        iso
    );
    for (offset, value) in [
        (24, u32::MAX),
        (32, 1025),
        (32, u32::MAX - 1),
        (16, 16),
        (12, 7),
        (80, u32::MAX),
    ] {
        let mut bad = bytes.clone();
        bad[offset..offset + 4].copy_from_slice(&value.to_be_bytes());
        assert!(Urb::read(&mut bad.as_slice(), |_| None).await.is_err());
    }
    for last in [0, 44, 48, 80, 95] {
        assert!(Urb::read(&mut &bytes[..last], |_| None).await.is_err());
    }
    assert!(submit(transfer, vec![]).encode().is_err());
    assert!(submit(
        Transfer {
            length: MAX_TRANSFER + 1,
            ..transfer
        },
        vec![]
    )
    .encode()
    .is_err());
}
