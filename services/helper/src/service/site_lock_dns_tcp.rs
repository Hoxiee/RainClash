use super::site_lock_dns::{question_keys, Matcher};
use socket2::{Domain, Protocol, Socket, Type};
use std::io::{self, Read, Write};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, TcpListener, TcpStream};
use std::os::fd::AsRawFd;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, RwLock};
use std::thread::{self, JoinHandle};
use std::time::Duration;

const MAX_CONNECTIONS: usize = 64;
const IO_TIMEOUT: Duration = Duration::from_secs(2);
const CLIENT_TIMEOUT: Duration = Duration::from_secs(30);
const ACCEPT_INTERVAL: Duration = Duration::from_millis(50);

type Policy = Arc<RwLock<Arc<Matcher>>>;

pub(super) struct TcpGateway {
    ports: (u16, u16),
    stop: Arc<AtomicBool>,
    alive: [Arc<AtomicBool>; 2],
    threads: Vec<JoinHandle<()>>,
}

impl TcpGateway {
    pub(super) fn start(policy: Policy) -> io::Result<Self> {
        let ipv4 = TcpListener::bind((Ipv4Addr::UNSPECIFIED, 0))?;
        let ipv6 = Socket::new(Domain::IPV6, Type::STREAM, Some(Protocol::TCP))?;
        ipv6.set_only_v6(true)?;
        ipv6.bind(&SocketAddr::from((Ipv6Addr::UNSPECIFIED, 0)).into())?;
        ipv6.listen(128)?;
        let ipv6: TcpListener = ipv6.into();
        ipv4.set_nonblocking(true)?;
        ipv6.set_nonblocking(true)?;
        let mut gateway = Self {
            ports: (ipv4.local_addr()?.port(), ipv6.local_addr()?.port()),
            stop: Arc::default(),
            alive: [Arc::default(), Arc::default()],
            threads: Vec::new(),
        };
        let active = Arc::new(AtomicUsize::new(0));
        for (index, listener) in [ipv4, ipv6].into_iter().enumerate() {
            let policy = policy.clone();
            let stop = gateway.stop.clone();
            let alive = gateway.alive[index].clone();
            let active = active.clone();
            alive.store(true, Ordering::Release);
            match thread::Builder::new()
                .name(format!("site-lock-dns-tcp-{index}"))
                .spawn(move || accept(listener, policy, stop, alive, active))
            {
                Ok(thread) => gateway.threads.push(thread),
                Err(error) => return Err(error),
            }
        }
        Ok(gateway)
    }

    pub(super) fn ports(&self) -> Option<(u16, u16)> {
        self.alive
            .iter()
            .all(|alive| alive.load(Ordering::Acquire))
            .then_some(self.ports)
    }
}

impl Drop for TcpGateway {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        for thread in self.threads.drain(..) {
            let _ = thread.join();
        }
    }
}

struct Liveness(Arc<AtomicBool>);

impl Drop for Liveness {
    fn drop(&mut self) {
        self.0.store(false, Ordering::Release);
    }
}

struct Permit(Arc<AtomicUsize>);

impl Drop for Permit {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::AcqRel);
    }
}

fn accept(
    listener: TcpListener,
    policy: Policy,
    stop: Arc<AtomicBool>,
    alive: Arc<AtomicBool>,
    active: Arc<AtomicUsize>,
) {
    let _alive = Liveness(alive);
    while !stop.load(Ordering::Acquire) {
        match listener.accept() {
            Ok((stream, _)) => {
                if active
                    .fetch_update(Ordering::AcqRel, Ordering::Acquire, |count| {
                        (count < MAX_CONNECTIONS).then_some(count + 1)
                    })
                    .is_err()
                {
                    continue;
                }
                let permit = Permit(active.clone());
                let policy = policy.clone();
                let _ = thread::Builder::new()
                    .name("site-lock-dns-client".into())
                    .spawn(move || {
                        let _permit = permit;
                        if let Ok(original) = original_destination(&stream) {
                            let _ = serve_connection(stream, original, &policy, marked_connect);
                        }
                    });
            }
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                thread::sleep(ACCEPT_INTERVAL);
            }
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => {
                eprintln!("Helper TCP DNS listener failed: {error}");
                break;
            }
        }
    }
}

pub(super) fn marked_connect(address: SocketAddr, mark: u32) -> io::Result<TcpStream> {
    let domain = if address.is_ipv4() {
        Domain::IPV4
    } else {
        Domain::IPV6
    };
    let socket = Socket::new(domain, Type::STREAM, Some(Protocol::TCP))?;
    socket.set_mark(mark)?;
    socket.connect_timeout(&address.into(), IO_TIMEOUT)?;
    Ok(socket.into())
}

fn original_destination(stream: &TcpStream) -> io::Result<SocketAddr> {
    let mut storage: libc::sockaddr_storage = unsafe { std::mem::zeroed() };
    let mut size = std::mem::size_of_val(&storage) as libc::socklen_t;
    let level = if stream.local_addr()?.is_ipv4() {
        libc::SOL_IP
    } else {
        libc::SOL_IPV6
    };
    // SO_ORIGINAL_DST is 80 for both IP families and returns the pre-NAT socket address.
    let result = unsafe {
        libc::getsockopt(
            stream.as_raw_fd(),
            level,
            80,
            &mut storage as *mut _ as *mut libc::c_void,
            &mut size,
        )
    };
    if result != 0 {
        return Err(io::Error::last_os_error());
    }
    let address = match i32::from(storage.ss_family) {
        libc::AF_INET if size as usize >= std::mem::size_of::<libc::sockaddr_in>() => {
            let address = unsafe { &*(&storage as *const _ as *const libc::sockaddr_in) };
            SocketAddr::new(
                IpAddr::V4(Ipv4Addr::from(address.sin_addr.s_addr.to_ne_bytes())),
                u16::from_be(address.sin_port),
            )
        }
        libc::AF_INET6 if size as usize >= std::mem::size_of::<libc::sockaddr_in6>() => {
            let address = unsafe { &*(&storage as *const _ as *const libc::sockaddr_in6) };
            SocketAddr::V6(std::net::SocketAddrV6::new(
                Ipv6Addr::from(address.sin6_addr.s6_addr),
                u16::from_be(address.sin6_port),
                0,
                address.sin6_scope_id,
            ))
        }
        _ => return Err(invalid("invalid original DNS destination")),
    };
    if address.port() != 53 || address.ip().is_unspecified() || address.ip().is_multicast() {
        return Err(invalid("TCP DNS requires a redirected port 53 connection"));
    }
    Ok(address)
}

fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

fn read_frame(stream: &mut TcpStream) -> io::Result<Vec<u8>> {
    let mut prefix = [0; 2];
    stream.read_exact(&mut prefix)?;
    let length = usize::from(u16::from_be_bytes(prefix));
    if length < 12 {
        return Err(invalid("invalid TCP DNS message length"));
    }
    let mut message = vec![0; length];
    stream.read_exact(&mut message)?;
    Ok(message)
}

fn write_frame(stream: &mut TcpStream, message: &[u8]) -> io::Result<()> {
    stream.write_all(&(message.len() as u16).to_be_bytes())?;
    stream.write_all(message)
}

fn serve_connection(
    mut client: TcpStream,
    original: SocketAddr,
    policy: &RwLock<Arc<Matcher>>,
    connect: fn(SocketAddr, u32) -> io::Result<TcpStream>,
) -> io::Result<()> {
    client.set_read_timeout(Some(CLIENT_TIMEOUT))?;
    client.set_write_timeout(Some(IO_TIMEOUT))?;
    client.set_nodelay(true)?;
    loop {
        let query = read_frame(&mut client)?;
        exchange(&query, original, policy, connect, None, |reply| {
            write_frame(&mut client, reply)
        })?;
    }
}

pub(super) fn exchange(
    query: &[u8],
    original: SocketAddr,
    policy: &RwLock<Arc<Matcher>>,
    connect: fn(SocketAddr, u32) -> io::Result<TcpStream>,
    admission: Option<(&Arc<Matcher>, u64)>,
    mut publish: impl FnMut(&[u8]) -> io::Result<()>,
) -> io::Result<()> {
    let questions = question_keys(query).ok_or_else(|| invalid("invalid DNS questions"))?;
    if questions.is_empty() || query[2] & 0x80 != 0 {
        return Err(invalid("DNS requires a query"));
    }
    for _ in 0..3 {
        let (admitted, revision, target) = {
            let current = policy.read().unwrap_or_else(|e| e.into_inner());
            if admission.is_some_and(|(expected, epoch)| {
                !Arc::ptr_eq(&current, expected) || current.revision() != epoch
            }) {
                return Err(invalid("work DNS admission expired"));
            }
            let target = current
                .tcp_target(&questions, original)
                .ok_or_else(|| invalid("work resolver unavailable"))?;
            if admission.is_some() && target.mark != super::site_lock_dns::TCP_WORK_MARK {
                return Err(invalid("work DNS ownership changed"));
            }
            (current.clone(), current.revision(), target)
        };
        let mut upstream = connect(target.address, target.mark)?;
        upstream.set_read_timeout(Some(IO_TIMEOUT))?;
        upstream.set_write_timeout(Some(IO_TIMEOUT))?;
        upstream.set_nodelay(true)?;
        {
            let current = policy.read().unwrap_or_else(|e| e.into_inner());
            if !Arc::ptr_eq(&current, &admitted)
                || current.revision() != revision
                || current.tcp_target(&questions, original) != Some(target)
            {
                continue;
            }
            write_frame(&mut upstream, query)?;
        }
        let reply = read_frame(&mut upstream)?;
        if reply[..2] != query[..2]
            || reply[2] & 0x80 == 0
            || reply[2] & 0x78 != query[2] & 0x78
            || question_keys(&reply).as_ref() != Some(&questions)
        {
            return Err(invalid("mismatched TCP DNS reply"));
        }
        let current = policy.read().unwrap_or_else(|e| e.into_inner());
        if !Arc::ptr_eq(&current, &admitted)
            || current.revision() != revision
            || current.tcp_target(&questions, original) != Some(target)
        {
            continue;
        }
        return publish(&reply);
    }
    Err(invalid("DNS policy kept changing"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::service::site_lock_dns::Names;
    use std::sync::mpsc;

    fn query(name: &str, id: u16) -> Vec<u8> {
        let mut packet = vec![0, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0];
        packet[..2].copy_from_slice(&id.to_be_bytes());
        for label in name.split('.') {
            packet.push(label.len() as u8);
            packet.extend(label.bytes());
        }
        packet.extend([0, 0, 1, 0, 1]);
        packet
    }

    fn connect(address: SocketAddr, _: u32) -> io::Result<TcpStream> {
        TcpStream::connect_timeout(&address, IO_TIMEOUT)
    }

    fn work(target: Option<SocketAddr>) -> Arc<Matcher> {
        let mut matcher = Matcher::new(
            &Names {
                suffix: vec!["work.test".into()],
                ..Names::default()
            },
            &[],
        )
        .unwrap();
        matcher.set_tcp_target(target);
        Arc::new(matcher)
    }

    fn client(policy: Policy, original: SocketAddr) -> (TcpStream, JoinHandle<io::Result<()>>) {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let client = connect(listener.local_addr().unwrap(), 0).unwrap();
        client.set_read_timeout(Some(IO_TIMEOUT)).unwrap();
        let (server, _) = listener.accept().unwrap();
        let thread = thread::spawn(move || serve_connection(server, original, &policy, connect));
        (client, thread)
    }

    fn upstream(
        marker: u8,
        pause: bool,
    ) -> (
        SocketAddr,
        mpsc::Receiver<()>,
        mpsc::Sender<()>,
        JoinHandle<()>,
    ) {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let address = listener.local_addr().unwrap();
        let (arrived, receive) = mpsc::channel();
        let (release, wait) = mpsc::channel();
        let thread = thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            stream.set_read_timeout(Some(IO_TIMEOUT)).unwrap();
            let mut reply = read_frame(&mut stream).unwrap();
            arrived.send(()).unwrap();
            if pause {
                wait.recv_timeout(IO_TIMEOUT).unwrap();
            }
            reply[2] |= 0x80;
            reply[3] = marker;
            write_frame(&mut stream, &reply).unwrap();
        });
        (address, receive, release, thread)
    }

    #[test]
    fn personal_then_work_uses_separate_message_routes() {
        let (public, public_seen, _, public_thread) = upstream(3, false);
        let (core, core_seen, _, core_thread) = upstream(2, false);
        let policy = Arc::new(RwLock::new(work(Some(core))));
        let (mut client, gateway) = client(policy, public);
        write_frame(&mut client, &query("personal.test", 1)).unwrap();
        assert_eq!(read_frame(&mut client).unwrap()[3], 3);
        write_frame(&mut client, &query("db.work.test", 2)).unwrap();
        assert_eq!(read_frame(&mut client).unwrap()[3], 2);
        public_seen.recv_timeout(IO_TIMEOUT).unwrap();
        core_seen.recv_timeout(IO_TIMEOUT).unwrap();
        drop(client);
        assert!(gateway.join().unwrap().is_err());
        public_thread.join().unwrap();
        core_thread.join().unwrap();
    }

    #[test]
    fn changed_policy_discards_a_public_response_before_publication() {
        let (public, public_seen, release, public_thread) = upstream(3, true);
        let (core, core_seen, _, core_thread) = upstream(2, false);
        let policy = Arc::new(RwLock::new(Arc::new(Matcher::default())));
        let (mut client, gateway) = client(policy.clone(), public);
        write_frame(&mut client, &query("db.work.test", 7)).unwrap();
        public_seen.recv_timeout(IO_TIMEOUT).unwrap();
        *policy.write().unwrap() = work(Some(core));
        release.send(()).unwrap();
        assert_eq!(read_frame(&mut client).unwrap()[3], 2);
        core_seen.recv_timeout(IO_TIMEOUT).unwrap();
        drop(client);
        assert!(gateway.join().unwrap().is_err());
        public_thread.join().unwrap();
        core_thread.join().unwrap();
    }

    #[test]
    fn an_epoch_fence_revokes_publication_even_when_names_and_route_match() {
        let (public, public_seen, release, public_thread) = upstream(3, true);
        let policy = Arc::new(RwLock::new(Arc::new(Matcher::default())));
        let (mut client, gateway) = client(policy.clone(), public);
        write_frame(&mut client, &query("personal.test", 11)).unwrap();
        public_seen.recv_timeout(IO_TIMEOUT).unwrap();
        policy.write().unwrap().fence().unwrap();
        release.send(()).unwrap();
        assert!(
            read_frame(&mut client).is_err(),
            "pre-fence reply was published in a new epoch"
        );
        assert!(gateway.join().unwrap().is_err());
        public_thread.join().unwrap();
    }

    #[test]
    fn queued_udp_admission_cannot_send_or_publish_in_a_later_epoch() {
        let (core, arrived, release, upstream) = upstream(2, true);
        let admitted = work(Some(core));
        let policy = Arc::new(RwLock::new(admitted.clone()));
        let current = policy.clone();
        let request = thread::spawn(move || {
            let epoch = admitted.revision();
            exchange(
                &query("db.work.test", 19),
                "[2001:db8::53]:53".parse().unwrap(),
                &current,
                connect,
                Some((&admitted, epoch)),
                |_| panic!("old UDP DNS reply published"),
            )
        });
        arrived.recv_timeout(IO_TIMEOUT).unwrap();
        policy.write().unwrap().fence().unwrap();
        release.send(()).unwrap();
        assert!(request.join().unwrap().is_err());
        upstream.join().unwrap();
        let admitted = policy.read().unwrap().clone();
        let epoch = admitted.revision();
        policy.write().unwrap().fence().unwrap();
        assert!(exchange(
            &query("db.work.test", 20),
            "[2001:db8::53]:53".parse().unwrap(),
            &policy,
            |_, _| panic!("queued stale UDP query reached upstream"),
            Some((&admitted, epoch)),
            |_| Ok(())
        )
        .is_err());
    }

    #[test]
    fn unavailable_core_never_becomes_a_public_fallback() {
        let public = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        public.set_nonblocking(true).unwrap();
        let policy = Arc::new(RwLock::new(work(None)));
        let (mut client, gateway) = client(policy, public.local_addr().unwrap());
        write_frame(&mut client, &query("db.work.test", 9)).unwrap();
        assert!(read_frame(&mut client).is_err());
        assert!(gateway.join().unwrap().is_err());
        assert_eq!(
            public.accept().unwrap_err().kind(),
            io::ErrorKind::WouldBlock
        );
    }

    #[test]
    fn unpublished_policy_refuses_even_personal_dns() {
        let matcher = Matcher::unavailable();
        let questions = question_keys(&query("personal.test", 1)).unwrap();
        assert_eq!(
            matcher.tcp_target(&questions, "127.0.0.1:53".parse().unwrap()),
            None
        );
    }

    #[test]
    fn direct_connections_cannot_use_the_redirect_listener_as_a_proxy() {
        let gateway = TcpGateway::start(Arc::new(RwLock::new(work(None)))).unwrap();
        let (port, _) = gateway.ports().unwrap();
        let mut stream = connect(SocketAddr::from((Ipv4Addr::LOCALHOST, port)), 0).unwrap();
        stream.set_read_timeout(Some(IO_TIMEOUT)).unwrap();
        let _ = write_frame(&mut stream, &query("personal.test", 1));
        assert!(read_frame(&mut stream).is_err());
    }
}
