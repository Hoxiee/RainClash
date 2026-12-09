use super::site_lock_dns::{ip_payload, question_keys, read_name, Matcher, UDP_REPLY_MARK};
use super::site_lock_dns_tcp::{exchange, marked_connect};
use socket2::{Domain, Protocol, Socket, Type};
use std::io;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, SocketAddrV6};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::mpsc::{self, SyncSender};
use std::sync::{Arc, Mutex, RwLock};
use std::thread::{self, JoinHandle};
use std::time::Duration;

const WORKERS: usize = 8;
const BACKLOG: usize = 64;
const MAX_UDP_REPLY: usize = 1232;

pub(super) struct UdpProxy {
    sender: Option<SyncSender<Request>>,
    stop: Arc<AtomicBool>,
    alive: Arc<AtomicUsize>,
    threads: Vec<JoinHandle<()>>,
}

struct Request {
    client: SocketAddr,
    server: SocketAddr,
    query: Vec<u8>,
    admitted: Arc<Matcher>,
    epoch: u64,
}

impl Request {
    fn parse(packet: &[u8], interface: u32, admitted: Arc<Matcher>) -> Option<Self> {
        if interface == 0 {
            return None;
        }
        let (protocol, udp) = ip_payload(packet)?;
        if protocol != 17
            || udp.len() < 20
            || udp[2..4] != 53u16.to_be_bytes()
            || usize::from(u16::from_be_bytes([udp[4], udp[5]])) != udp.len()
        {
            return None;
        }
        let (client, server) = match packet.first()? >> 4 {
            4 => (
                IpAddr::V4(Ipv4Addr::from(
                    <[u8; 4]>::try_from(packet.get(12..16)?).ok()?,
                )),
                IpAddr::V4(Ipv4Addr::from(
                    <[u8; 4]>::try_from(packet.get(16..20)?).ok()?,
                )),
            ),
            6 => (
                IpAddr::V6(Ipv6Addr::from(
                    <[u8; 16]>::try_from(packet.get(8..24)?).ok()?,
                )),
                IpAddr::V6(Ipv6Addr::from(
                    <[u8; 16]>::try_from(packet.get(24..40)?).ok()?,
                )),
            ),
            _ => return None,
        };
        if [client, server].iter().any(|ip| {
            ip.is_unspecified()
                || ip.is_multicast()
                || matches!(ip, IpAddr::V6(ip) if ip.to_ipv4_mapped().is_some())
        }) {
            return None;
        }
        let query = &udp[8..];
        if query[2] & 0x80 != 0 || question_keys(query)?.is_empty() {
            return None;
        }
        let endpoint = |ip, port| match ip {
            IpAddr::V4(ip) => SocketAddr::from((ip, port)),
            IpAddr::V6(ip) => SocketAddr::V6(SocketAddrV6::new(
                ip,
                port,
                0,
                if ip.is_unicast_link_local() {
                    interface
                } else {
                    0
                },
            )),
        };
        Some(Self {
            client: endpoint(client, u16::from_be_bytes([udp[0], udp[1]])),
            server: endpoint(server, 53),
            query: query.to_vec(),
            epoch: admitted.revision(),
            admitted,
        })
    }
}

impl UdpProxy {
    pub(super) fn start(policy: Arc<RwLock<Arc<Matcher>>>) -> io::Result<Self> {
        let (sender, receiver) = mpsc::sync_channel::<Request>(BACKLOG);
        let receiver = Arc::new(Mutex::new(receiver));
        let mut proxy = Self {
            sender: Some(sender),
            stop: Arc::default(),
            alive: Arc::default(),
            threads: Vec::new(),
        };
        for index in 0..WORKERS {
            let socket = Socket::new(
                Domain::IPV6,
                Type::RAW,
                Some(Protocol::from(libc::IPPROTO_RAW)),
            )?;
            socket.set_mark(UDP_REPLY_MARK)?;
            let ipv4 = Socket::new(
                Domain::IPV4,
                Type::RAW,
                Some(Protocol::from(libc::IPPROTO_RAW)),
            )?;
            ipv4.set_mark(UDP_REPLY_MARK)?;
            ipv4.set_write_timeout(Some(Duration::from_secs(2)))?;
            socket.set_write_timeout(Some(Duration::from_secs(2)))?;
            let receiver = receiver.clone();
            let policy = policy.clone();
            let stop = proxy.stop.clone();
            let alive = proxy.alive.clone();
            alive.fetch_add(1, Ordering::AcqRel);
            let thread = thread::Builder::new()
                .name(format!("site-lock-dns-udp-{index}"))
                .spawn(move || {
                    struct Liveness(Arc<AtomicUsize>);
                    impl Drop for Liveness {
                        fn drop(&mut self) {
                            self.0.fetch_sub(1, Ordering::AcqRel);
                        }
                    }
                    let _alive = Liveness(alive);
                    while !stop.load(Ordering::Acquire) {
                        let request = receiver.lock().unwrap_or_else(|e| e.into_inner()).recv();
                        let Ok(request) = request else { break };
                        if stop.load(Ordering::Acquire) {
                            break;
                        }
                        let _ = exchange(
                            &request.query,
                            request.server,
                            &policy,
                            marked_connect,
                            Some((&request.admitted, request.epoch)),
                            |reply| {
                                if stop.load(Ordering::Acquire) {
                                    return Err(io::ErrorKind::Interrupted.into());
                                }
                                let reply = udp_reply(&request.query, reply)
                                    .ok_or(io::ErrorKind::InvalidData)?;
                                let packet = response_packet(&request, &reply);
                                let mut destination = request.client;
                                destination.set_port(0);
                                let socket = if destination.is_ipv4() {
                                    &ipv4
                                } else {
                                    &socket
                                };
                                let sent = socket.send_to(&packet, &destination.into())?;
                                if sent != packet.len() {
                                    return Err(io::ErrorKind::WriteZero.into());
                                }
                                Ok(())
                            },
                        );
                    }
                })?;
            proxy.threads.push(thread);
        }
        Ok(proxy)
    }

    pub(super) fn running(&self) -> bool {
        !self.stop.load(Ordering::Acquire) && self.alive.load(Ordering::Acquire) == WORKERS
    }

    pub(super) fn submit(&self, packet: &[u8], interface: u32, admitted: Arc<Matcher>) {
        if self.running() {
            if let (Some(sender), Some(request)) =
                (&self.sender, Request::parse(packet, interface, admitted))
            {
                let _ = sender.try_send(request);
            }
        }
    }
}

impl Drop for UdpProxy {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        self.sender.take();
        for thread in self.threads.drain(..) {
            let _ = thread.join();
        }
    }
}

fn question_end(message: &[u8]) -> Option<usize> {
    let mut position = 12;
    for _ in 0..u16::from_be_bytes([*message.get(4)?, *message.get(5)?]) {
        position = read_name(message, position)?.1.checked_add(4)?;
        message.get(..position)?;
    }
    Some(position)
}

fn udp_reply(query: &[u8], reply: &[u8]) -> Option<Vec<u8>> {
    let end = question_end(query)?;
    let mut position = end;
    let mut size = 512;
    for section in [6, 8, 10] {
        for _ in 0..u16::from_be_bytes([*query.get(section)?, *query.get(section + 1)?]) {
            position = read_name(query, position)?.1;
            let fields = query.get(position..position + 10)?;
            if section == 10 && fields[..2] == 41u16.to_be_bytes() {
                size = usize::from(u16::from_be_bytes([fields[2], fields[3]]))
                    .clamp(512, MAX_UDP_REPLY);
            }
            position += 10 + usize::from(u16::from_be_bytes([fields[8], fields[9]]));
            query.get(..position)?;
        }
    }
    if reply.len() <= size {
        return Some(reply.to_vec());
    }
    if end > size {
        return None;
    }
    let mut truncated = query[..end].to_vec();
    truncated[2..4].copy_from_slice(&reply[2..4]);
    truncated[2] |= 0x82;
    truncated[6..12].fill(0);
    Some(truncated)
}

fn response_packet(request: &Request, reply: &[u8]) -> Vec<u8> {
    let length = (8 + reply.len()) as u16;
    let (mut packet, offset, pseudo) = match (request.server.ip(), request.client.ip()) {
        (IpAddr::V4(server), IpAddr::V4(client)) => {
            let mut packet = vec![0u8; 28];
            packet[0] = 0x45;
            packet[2..4].copy_from_slice(&(20 + length).to_be_bytes());
            packet[8] = 64;
            packet[9] = 17;
            packet[12..16].copy_from_slice(&server.octets());
            packet[16..20].copy_from_slice(&client.octets());
            let sum = checksum(&packet[..20]);
            packet[10..12].copy_from_slice(&finish_checksum(sum).to_be_bytes());
            let pseudo = checksum(&packet[12..20]);
            (packet, 20, pseudo)
        }
        (IpAddr::V6(server), IpAddr::V6(client)) => {
            let mut packet = vec![0u8; 48];
            packet[0] = 0x60;
            packet[4..6].copy_from_slice(&length.to_be_bytes());
            packet[6] = 17;
            packet[7] = 64;
            packet[8..24].copy_from_slice(&server.octets());
            packet[24..40].copy_from_slice(&client.octets());
            let pseudo = checksum(&packet[8..40]);
            (packet, 40, pseudo)
        }
        _ => unreachable!("captured DNS endpoints share an IP family"),
    };
    packet[offset..offset + 2].copy_from_slice(&53u16.to_be_bytes());
    packet[offset + 2..offset + 4].copy_from_slice(&request.client.port().to_be_bytes());
    packet[offset + 4..offset + 6].copy_from_slice(&length.to_be_bytes());
    packet.extend_from_slice(reply);
    let sum = pseudo + u32::from(length) + 17 + checksum(&packet[offset..]);
    let checksum = finish_checksum(sum);
    let checksum = if checksum == 0 { 0xffff } else { checksum };
    packet[offset + 6..offset + 8].copy_from_slice(&checksum.to_be_bytes());
    packet
}

fn finish_checksum(mut sum: u32) -> u16 {
    while sum > 0xffff {
        sum = (sum & 0xffff) + (sum >> 16);
    }
    !(sum as u16)
}

fn checksum(bytes: &[u8]) -> u32 {
    bytes
        .chunks(2)
        .map(|pair| u32::from(pair[0]) << 8 | u32::from(*pair.get(1).unwrap_or(&0)))
        .sum()
}

#[cfg(test)]
pub(super) fn probe_reply_confinement(directory: &std::path::Path) {
    use std::time::{Instant, SystemTime, UNIX_EPOCH};
    for (family, client, server) in [
        (Domain::IPV4, "192.0.2.14:18082", "192.0.2.13:53"),
        (Domain::IPV6, "[2001:db8:3::2]:18082", "[2001:db8:3::1]:53"),
    ] {
        let request = Request {
            client: client.parse().unwrap(),
            server: server.parse().unwrap(),
            query: Vec::new(),
            admitted: Arc::default(),
            epoch: 0,
        };
        let socket =
            Socket::new(family, Type::RAW, Some(Protocol::from(libc::IPPROTO_RAW))).unwrap();
        let token = || {
            format!(
                "{:032x}",
                SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .unwrap()
                    .as_nanos()
            )
        };
        let control = token();
        let packet = response_packet(&request, control.as_bytes());
        let mut destination = request.client;
        destination.set_port(0);
        socket.send_to(&packet, &destination.into()).unwrap();
        let deadline = Instant::now() + Duration::from_secs(1);
        while !std::fs::read_to_string(directory.join("personal.jsonl"))
            .unwrap()
            .contains(&control)
        {
            assert!(
                Instant::now() < deadline,
                "raw reply witness did not detect the positive control"
            );
            thread::sleep(Duration::from_millis(10));
        }
        let forbidden = token();
        socket.set_mark(UDP_REPLY_MARK).unwrap();
        let packet = response_packet(&request, forbidden.as_bytes());
        assert_eq!(
            socket
                .send_to(&packet, &destination.into())
                .unwrap_err()
                .kind(),
            io::ErrorKind::PermissionDenied
        );
        assert!(!std::fs::read_to_string(directory.join("personal.jsonl"))
            .unwrap()
            .contains(&forbidden));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn query() -> Vec<u8> {
        let mut query = vec![0x12, 0x34, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0];
        query.extend_from_slice(b"\x02db\x04work\x04test\0\0\x01\0\x01");
        query
    }

    fn request() -> Request {
        Request {
            client: "[fe80::2%3]:15353".parse().unwrap(),
            server: "[fe80::53%3]:53".parse().unwrap(),
            query: query(),
            admitted: Arc::default(),
            epoch: 0,
        }
    }

    #[test]
    fn response_preserves_endpoints_and_has_a_valid_ipv6_udp_checksum() {
        let request = request();
        let reply = query();
        let packet = response_packet(&request, &reply);
        assert_eq!(
            &packet[8..24],
            &match request.server.ip() {
                IpAddr::V6(ip) => ip.octets(),
                _ => unreachable!(),
            }
        );
        assert_eq!(
            &packet[24..40],
            &match request.client.ip() {
                IpAddr::V6(ip) => ip.octets(),
                _ => unreachable!(),
            }
        );
        assert_eq!(
            u16::from_be_bytes([packet[42], packet[43]]),
            request.client.port()
        );
        let mut sum =
            checksum(&packet[8..]) + u32::from(u16::from_be_bytes([packet[4], packet[5]])) + 17;
        while sum > 0xffff {
            sum = (sum & 0xffff) + (sum >> 16);
        }
        assert_eq!(sum, 0xffff);
        assert_ne!(&packet[46..48], &[0, 0]);
    }

    #[test]
    fn capture_uses_output_interface_for_link_local_scope_and_rejects_fragments() {
        let request = request();
        let mut packet = response_packet(&request, &query());
        packet[40..42].copy_from_slice(&15353u16.to_be_bytes());
        packet[42..44].copy_from_slice(&53u16.to_be_bytes());
        let captured = Request::parse(&packet, 7, Arc::default()).unwrap();
        assert_eq!(
            match captured.client {
                SocketAddr::V6(ip) => ip.scope_id(),
                _ => 0,
            },
            7
        );
        assert_eq!(
            match captured.server {
                SocketAddr::V6(ip) => ip.scope_id(),
                _ => 0,
            },
            7
        );
        assert!(Request::parse(&packet, 0, Arc::default()).is_none());
        packet[6] = 44;
        assert!(Request::parse(&packet, 7, Arc::default()).is_none());
    }

    #[test]
    fn tcp_reply_is_truncated_to_the_original_udp_limit() {
        let query = query();
        let mut reply = query.clone();
        reply[2] |= 0x80;
        reply[7] = 1;
        reply.resize(600, 0);
        let truncated = udp_reply(&query, &reply).unwrap();
        assert_eq!(truncated.len(), query.len());
        assert_eq!(truncated[2] & 0x82, 0x82);
        assert_eq!(question_keys(&truncated), question_keys(&query));
        assert_eq!(&truncated[6..12], &[0; 6]);
        let mut edns = query;
        edns[11] = 1;
        edns.extend_from_slice(&[0, 0, 41, 0x10, 0, 0, 0, 0, 0, 0, 0]);
        assert_eq!(udp_reply(&edns, &reply).unwrap(), reply);
        reply.resize(1300, 0);
        assert!(udp_reply(&edns, &reply).unwrap().len() <= MAX_UDP_REPLY);
        edns.pop();
        assert!(udp_reply(&edns, &reply).is_none());
    }
}
