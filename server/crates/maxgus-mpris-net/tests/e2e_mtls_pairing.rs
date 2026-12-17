use bytes::Bytes;
use futures_util::{SinkExt, StreamExt};
use maxgus_mpris_audio::{MockAudioBackend, MockSpectrumProvider};
use maxgus_mpris_linux::MockMediaBackend;
use maxgus_mpris_net::art::ArtCache;
use maxgus_mpris_net::control::{
    run_control_server, send_control_request, ControlRequest, ControlResponse,
};
use maxgus_mpris_net::identity::ServerIdentity;
use maxgus_mpris_net::pairing::{derive_sas_code, PairingManager, TrustStore};
use maxgus_mpris_net::proto::{
    audio_command, decode_compact_spectrum, envelope, player_command, ArtRequest, AudioCommand,
    Envelope, PairDecision, PairRequest, PlaybackStatus, PlayerCommand, SetSinkVolume,
    SpectrumSubscription,
};
use maxgus_mpris_net::server::{run_ws_server, ServerContext};
use prost::Message as ProstMessage;
use rcgen::{CertificateParams, DnType, KeyPair, PKCS_ECDSA_P256_SHA256};
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::{ClientConfig, DigitallySignedStruct, RootCertStore, SignatureScheme};
use rustls_pki_types::{CertificateDer, PrivateKeyDer, ServerName, UnixTime};
use std::sync::Arc;
use std::time::Duration;
use tempfile::tempdir;
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::watch;
use tokio_rustls::TlsConnector;
use tokio_tungstenite::tungstenite::Message as WsMessage;

/// Test verifier that accepts a server presenting our expected CA-signed server cert.
#[derive(Debug)]
struct PinnedCertVerifier {
    expected_der: Vec<u8>,
}

impl ServerCertVerifier for PinnedCertVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        if end_entity.as_ref() == self.expected_der.as_slice() {
            Ok(ServerCertVerified::assertion())
        } else {
            Err(rustls::Error::InvalidCertificate(
                rustls::CertificateError::UnknownIssuer,
            ))
        }
    }

    fn verify_tls12_signature(
        &self,
        _message: &[u8],
        _cert: &CertificateDer<'_>,
        _dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        Ok(HandshakeSignatureValid::assertion())
    }

    fn verify_tls13_signature(
        &self,
        _message: &[u8],
        _cert: &CertificateDer<'_>,
        _dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        Ok(HandshakeSignatureValid::assertion())
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        vec![
            SignatureScheme::ECDSA_NISTP256_SHA256,
            SignatureScheme::ECDSA_NISTP384_SHA384,
            SignatureScheme::ED25519,
            SignatureScheme::RSA_PSS_SHA256,
        ]
    }
}

#[tokio::test]
async fn full_pairing_mtls_media_audio_spectrum_and_revocation() {
    let dir = tempdir().unwrap();
    let identity = Arc::new(ServerIdentity::load_or_generate(dir.path(), &[]).unwrap());
    let trust_store =
        Arc::new(TrustStore::load_or_create(&dir.path().join("trusted_clients.toml")).unwrap());
    let pairing = Arc::new(PairingManager::new());
    let art_cache = Arc::new(ArtCache::new());
    let sample_art_hash =
        art_cache.insert_bytes("image/png".into(), Bytes::from_static(&[0x89, 0x50, 0x4E, 0x47, 1, 2, 3]));

    let media = Arc::new(MockMediaBackend::new());
    let audio = Arc::new(MockAudioBackend::new());
    let spectrum = Arc::new(MockSpectrumProvider::new());

    let ctx = Arc::new(ServerContext::new(
        identity.clone(),
        trust_store.clone(),
        pairing.clone(),
        art_cache.clone(),
        media,
        audio,
        Some(spectrum),
        true,
    ));

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let socket_path = dir.path().join("maxgus-mpris.sock");
    let (shutdown_tx, shutdown_rx) = watch::channel(false);

    let ws_handle = tokio::spawn(run_ws_server(listener, ctx.clone(), shutdown_rx.clone()));
    let ctl_handle = tokio::spawn(run_control_server(
        socket_path.clone(),
        ctx.clone(),
        shutdown_rx.clone(),
    ));

    // Give control socket a moment to bind.
    tokio::time::sleep(Duration::from_millis(40)).await;

    #[allow(deprecated)]
    let provider = Arc::new(rustls::crypto::ring::default_provider());

    // 1. Unauthenticated connection to /v1/ws MUST be rejected with 403 Forbidden.
    {
        let client_cfg = ClientConfig::builder_with_provider(provider.clone())
            .with_protocol_versions(&[&rustls::version::TLS13])
            .unwrap()
            .dangerous()
            .with_custom_certificate_verifier(Arc::new(PinnedCertVerifier {
                expected_der: identity.server_cert_der().to_vec(),
            }))
            .with_no_client_auth();
        let connector = TlsConnector::from(Arc::new(client_cfg));
        let tcp = TcpStream::connect(addr).await.unwrap();
        let tls = connector
            .connect(ServerName::try_from("localhost").unwrap(), tcp)
            .await
            .unwrap();
        let ws_res = tokio_tungstenite::client_async(format!("wss://localhost:{}/v1/ws", addr.port()), tls).await;
        assert!(ws_res.is_err(), "unpaired client must not upgrade /v1/ws");
    }

    // 2. Pair a new client over /v1/pair + approve via Unix control socket.
    let client_key = KeyPair::generate_for(&PKCS_ECDSA_P256_SHA256).unwrap();
    let mut csr_params = CertificateParams::new(vec![]).unwrap();
    csr_params
        .distinguished_name
        .push(DnType::CommonName, "Test MacBook");
    let csr = csr_params.serialize_request(&client_key).unwrap();
    let client_nonce = vec![0x42u8; 32];

    let (device_id, signed_cert_der) = {
        let client_cfg = ClientConfig::builder_with_provider(provider.clone())
            .with_protocol_versions(&[&rustls::version::TLS13])
            .unwrap()
            .dangerous()
            .with_custom_certificate_verifier(Arc::new(PinnedCertVerifier {
                expected_der: identity.server_cert_der().to_vec(),
            }))
            .with_no_client_auth();
        let connector = TlsConnector::from(Arc::new(client_cfg));
        let tcp = TcpStream::connect(addr).await.unwrap();
        let tls = connector
            .connect(ServerName::try_from("localhost").unwrap(), tcp)
            .await
            .unwrap();
        let (mut ws, _) = tokio_tungstenite::client_async(
            format!("wss://localhost:{}/v1/pair", addr.port()),
            tls,
        )
        .await
        .unwrap();

        let pair_req = Envelope::new(
            1,
            envelope::Payload::PairRequest(PairRequest {
                device_name: "Test MacBook".into(),
                platform: "macos".into(),
                client_public_key_der: csr.der().to_vec(),
                client_nonce: client_nonce.clone(),
            }),
        );
        ws.send(WsMessage::Binary(pair_req.encode_to_bytes()))
            .await
            .unwrap();

        let Some(Ok(WsMessage::Binary(pending_raw))) = ws.next().await else {
            panic!("expected PairPending frame");
        };
        let pending_env = Envelope::decode(pending_raw).unwrap();
        let Some(envelope::Payload::PairPending(pending)) = pending_env.payload else {
            panic!("expected PairPending payload");
        };

        let client_sas = derive_sas_code(
            identity.fingerprint_bytes(),
            csr.der(),
            &client_nonce,
            &pending.server_nonce,
        );

        // Verify `maxgus-mpris-ctl pair list` sees the exact same SAS code!
        let list_resp = send_control_request(&socket_path, &ControlRequest::PairList)
            .await
            .unwrap();
        let ControlResponse::PendingPairings(items) = list_resp else {
            panic!("expected PendingPairings");
        };
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].request_id, pending.request_id);
        assert_eq!(items[0].sas_code, client_sas);

        // Approve via control socket!
        let approve_resp = send_control_request(
            &socket_path,
            &ControlRequest::PairApprove {
                request_id: pending.request_id.clone(),
            },
        )
        .await
        .unwrap();
        assert!(matches!(approve_resp, ControlResponse::PairApproved(_)));

        // Client receives PairResult(APPROVED) with signed cert!
        let Some(Ok(WsMessage::Binary(result_raw))) = ws.next().await else {
            panic!("expected PairResult frame");
        };
        let result_env = Envelope::decode(result_raw).unwrap();
        let Some(envelope::Payload::PairResult(res)) = result_env.payload else {
            panic!("expected PairResult payload");
        };
        assert_eq!(res.decision, PairDecision::Approved as i32);
        assert!(!res.signed_client_cert_der.is_empty());
        (res.device_id, res.signed_client_cert_der)
    };

    // 3. Connect authenticated mTLS session on /v1/ws using the server-CA-signed client cert!
    let mut root_store = RootCertStore::empty();
    root_store
        .add(CertificateDer::from(identity.ca_cert_der().to_vec()))
        .unwrap();

    let mtls_cfg = ClientConfig::builder_with_provider(provider.clone())
        .with_protocol_versions(&[&rustls::version::TLS13])
        .unwrap()
        .with_root_certificates(root_store)
        .with_client_auth_cert(
            vec![CertificateDer::from(signed_cert_der.clone())],
            PrivateKeyDer::try_from(client_key.serialize_der()).unwrap(),
        )
        .unwrap();
    let mtls_connector = TlsConnector::from(Arc::new(mtls_cfg));

    let tcp = TcpStream::connect(addr).await.unwrap();
    let tls = mtls_connector
        .connect(ServerName::try_from("localhost").unwrap(), tcp)
        .await
        .unwrap();
    let (mut ws, _) = tokio_tungstenite::client_async(
        format!("wss://localhost:{}/v1/ws", addr.port()),
        tls,
    )
    .await
    .unwrap();

    // Expect ServerHello, PlayerSnapshot, AudioSnapshot.
    let mut got_hello = false;
    let mut got_players = false;
    let mut got_audio = false;
    for _ in 0..3 {
        let Some(Ok(WsMessage::Binary(raw))) = ws.next().await else {
            panic!("expected initial frame");
        };
        let env = Envelope::decode(raw).unwrap();
        match env.payload {
            Some(envelope::Payload::ServerHello(h)) => {
                assert_eq!(h.server_id, identity.server_id);
                assert!(h.supports_audio_control);
                assert!(h.supports_spectrum);
                got_hello = true;
            }
            Some(envelope::Payload::PlayerSnapshot(ps)) => {
                assert_eq!(ps.players.len(), 2);
                got_players = true;
            }
            Some(envelope::Payload::AudioSnapshot(a)) => {
                assert_eq!(a.sinks.len(), 3);
                got_audio = true;
            }
            other => panic!("unexpected initial payload: {other:?}"),
        }
    }
    assert!(got_hello && got_players && got_audio);

    // 4. Dispatch PlayerCommand(Pause) -> verify PlayerUpdated push event!
    let pause_cmd = Envelope::new(
        10,
        envelope::Payload::PlayerCommand(PlayerCommand {
            player_id: "org.mpris.MediaPlayer2.spotify".into(),
            action: Some(player_command::Action::Pause(true)),
        }),
    );
    ws.send(WsMessage::Binary(pause_cmd.encode_to_bytes()))
        .await
        .unwrap();
    let Some(Ok(WsMessage::Binary(upd_raw))) = ws.next().await else {
        panic!("expected PlayerUpdated");
    };
    let upd_env = Envelope::decode(upd_raw).unwrap();
    let Some(envelope::Payload::PlayerUpdated(pu)) = upd_env.payload else {
        panic!("expected PlayerUpdated payload");
    };
    assert_eq!(pu.player.unwrap().playback_status, PlaybackStatus::Paused as i32);

    // 5. Dispatch AudioCommand(SetSinkVolume) -> verify AudioUpdated push event!
    let vol_cmd = Envelope::new(
        11,
        envelope::Payload::AudioCommand(AudioCommand {
            action: Some(audio_command::Action::SetSinkVolume(SetSinkVolume {
                sink_id: String::new(),
                volume: 0.42,
            })),
        }),
    );
    ws.send(WsMessage::Binary(vol_cmd.encode_to_bytes()))
        .await
        .unwrap();
    let Some(Ok(WsMessage::Binary(aud_raw))) = ws.next().await else {
        panic!("expected AudioUpdated");
    };
    let aud_env = Envelope::decode(aud_raw).unwrap();
    let Some(envelope::Payload::AudioUpdated(au)) = aud_env.payload else {
        panic!("expected AudioUpdated payload");
    };
    let def = au
        .snapshot
        .unwrap()
        .sinks
        .into_iter()
        .find(|s| s.is_default)
        .unwrap();
    assert!((def.volume - 0.42).abs() < 0.01);

    // 6. Request proxied album artwork -> verify ArtResponse!
    let art_req = Envelope::new(
        12,
        envelope::Payload::ArtRequest(ArtRequest {
            art_hash: sample_art_hash.clone(),
            max_dimension: 512,
        }),
    );
    ws.send(WsMessage::Binary(art_req.encode_to_bytes()))
        .await
        .unwrap();
    let Some(Ok(WsMessage::Binary(art_raw))) = ws.next().await else {
        panic!("expected ArtResponse");
    };
    let art_env = Envelope::decode(art_raw).unwrap();
    let Some(envelope::Payload::ArtResponse(ar)) = art_env.payload else {
        panic!("expected ArtResponse payload");
    };
    assert_eq!(ar.art_hash, sample_art_hash);
    assert_eq!(ar.mime_type, "image/png");
    assert_eq!(ar.data, vec![0x89, 0x50, 0x4E, 0x47, 1, 2, 3]);

    // 7. Subscribe to spectrum -> receive compact 0x53 binary frame!
    let spec_sub = Envelope::new(
        13,
        envelope::Payload::SpectrumSubscription(SpectrumSubscription {
            enabled: true,
            band_count: 16,
            target_fps: 30,
        }),
    );
    ws.send(WsMessage::Binary(spec_sub.encode_to_bytes()))
        .await
        .unwrap();
    let Some(Ok(WsMessage::Binary(spec_raw))) =
        tokio::time::timeout(Duration::from_secs(2), ws.next())
            .await
            .unwrap()
    else {
        panic!("expected compact spectrum frame");
    };
    let bands = decode_compact_spectrum(&spec_raw).expect("valid compact 0x53 spectrum");
    assert_eq!(bands.len(), 16);

    // 8. Revoke client via control socket -> subsequent mTLS handshake MUST fail!
    let rev_resp = send_control_request(
        &socket_path,
        &ControlRequest::ClientsRevoke {
            device_id: device_id.clone(),
        },
    )
    .await
    .unwrap();
    assert!(matches!(
        rev_resp,
        ControlResponse::ClientRevoked { removed: true, .. }
    ));

    let tcp2 = TcpStream::connect(addr).await.unwrap();
    let tls2 = mtls_connector
        .connect(ServerName::try_from("localhost").unwrap(), tcp2)
        .await;
    // In TLS 1.3 the server sends a Certificate Revoked alert right after client Finished,
    // which surfaces either during connect() or on the first read/upgrade attempt.
    let revoked_rejected = match tls2 {
        Err(_) => true,
        Ok(stream) => tokio_tungstenite::client_async(
            format!("wss://localhost:{}/v1/ws", addr.port()),
            stream,
        )
        .await
        .is_err(),
    };
    assert!(revoked_rejected, "revoked client cert must be rejected");

    let _ = shutdown_tx.send(true);
    let _ = tokio::join!(ws_handle, ctl_handle);
}
