use super::*;
use crate::trusted_devices::client::Session as Trust;
use std::collections::VecDeque;

pub(super) struct Upgrade {
    pub path: crate::client::MeetDeskPath,
    pub startup: VecDeque<bytes::BytesMut>,
    pub trust: Trust,
}

impl Upgrade {
    // Keep processing the relay while the new host connection proves that it
    // accepted our grant. Replay its startup events through the normal decoder.
    pub async fn login<T: InvokeUiSession>(
        handler: &Session<T>,
        mut path: crate::client::MeetDeskPath,
    ) -> Option<Self> {
        let (peer, direct, key, _, _) = &mut path.0;
        if !*direct || !peer.is_secured() {
            return None;
        }
        let mut trust = Trust::new(&*handler.lc.read().ok()?, true, key.as_deref()).ok()?;
        let mut startup = VecDeque::new();
        let mut total = 0usize;
        let mut sent_login = false;
        loop {
            let bytes = peer.next().await?.ok()?;
            total = total.checked_add(bytes.len())?;
            if total > 4 * 1024 * 1024 || startup.len() >= 128 {
                return None;
            }
            match Message::parse_from_bytes(&bytes).ok()?.union {
                Some(message::Union::Hash(hash)) => {
                    if sent_login
                        || !handler
                            .handle_hash(&handler.password, hash, &mut trust, peer)
                            .await
                    {
                        return None;
                    }
                    sent_login = true;
                }
                Some(message::Union::LoginResponse(reply)) => {
                    if !sent_login
                        || !matches!(reply.union, Some(login_response::Union::PeerInfo(_)))
                    {
                        return None;
                    }
                    startup.push_back(bytes);
                    return Some(Self {
                        path,
                        startup,
                        trust,
                    });
                }
                _ => startup.push_back(bytes),
            }
        }
    }
}

#[cfg(all(test, windows, not(feature = "flutter")))]
mod tests {
    use super::*;
    use crate::ui::remote::SciterHandler;
    use hbb_common::sodiumoxide::crypto::secretbox;

    #[tokio::test]
    async fn promotion_requires_a_successful_login_on_the_new_stream() {
        for accepted in [false, true] {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let address = listener.local_addr().unwrap();
            let key = secretbox::gen_key();
            let client_key = key.clone();
            let host = tokio::spawn(async move {
                let (socket, address) = listener.accept().await.unwrap();
                let mut stream = Stream::from(socket, address);
                stream.set_key(key);
                let mut message = Message::new();
                message.set_hash(Hash {
                    salt: "salt".into(),
                    challenge: "challenge".into(),
                    ..Default::default()
                });
                stream.send(&message).await.unwrap();
                let bytes = stream.next().await.unwrap().unwrap();
                assert!(matches!(Message::parse_from_bytes(&bytes).unwrap().union,
                    Some(message::Union::LoginRequest(request)) if !request.password.is_empty()));
                let mut response = LoginResponse::new();
                if accepted {
                    response.set_peer_info(PeerInfo::new());
                } else {
                    response.set_error("authorization expired".into());
                }
                message.set_login_response(response);
                stream.send(&message).await.unwrap();
            });
            let socket = tokio::net::TcpStream::connect(address).await.unwrap();
            let mut stream = Stream::from(socket, address);
            stream.set_key(client_key);
            let mut session = Session::<SciterHandler>::default();
            session.password = "test-grant".into();
            let path = ((stream, true, None, None, "LAN"), (0, String::new()));
            let result = timeout(5000, Upgrade::login(&session, path)).await.unwrap();
            assert_eq!(result.is_some(), accepted);
            if let Some(upgrade) = result {
                assert_eq!(upgrade.startup.len(), 1);
                assert!(matches!(
                    Message::parse_from_bytes(&upgrade.startup[0])
                        .unwrap()
                        .union,
                    Some(message::Union::LoginResponse(_))
                ));
            }
            host.await.unwrap();
        }
    }
}
