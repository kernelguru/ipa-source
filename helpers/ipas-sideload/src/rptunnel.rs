// Wi-Fi tunnel with an RPPairing file (iOS 17.4+), like Xcode for wireless devices:
// TCP to the device's _remotepairing._tcp service → pair-verify with the RPPairing
// file → device opens a tunnel listener → TLS-PSK + CDTunnel → userspace TCP stack →
// RSD handshake. Services (installation_proxy, AFC, house_arrest …) are then reached
// through the tunnel. Same file in helpers/ipas-pair and helpers/ipas-sideload.

use std::{net::SocketAddr, time::Duration};

use idevice::{
    Idevice,
    remote_pairing::{RemotePairingClient, RpPairingFile, RpPairingSocket, connect_tls_psk_tunnel_native},
    rsd::RsdHandshake,
    tcp::{adapter::Adapter, handle::AdapterHandle},
};
use tokio::net::TcpStream;

pub struct RpTunnel {
    pub handle: AdapterHandle,
    pub handshake: RsdHandshake,
    // keeps the encrypted control channel open for the lifetime of the tunnel
    _control: RemotePairingClient<RpPairingSocket<TcpStream>>,
}

async fn tcp(addr: SocketAddr, what: &str) -> Result<TcpStream, String> {
    tokio::time::timeout(Duration::from_secs(8), TcpStream::connect(addr))
        .await
        .map_err(|_| format!("{what}: Zeitüberschreitung ({addr}) – Gerät eingeschaltet, entsperrt und im WLAN?"))?
        .map_err(|e| format!("{what}: {e} ({addr})"))
}

/// `addr`: IP + port of the device's `_remotepairing._tcp` service.
pub async fn open(addr: SocketAddr, rp_file: &str, host: &str) -> Result<RpTunnel, String> {
    let mut rpf = RpPairingFile::read_from_file(rp_file)
        .await
        .map_err(|e| format!("RPPairing-Datei: {e}"))?;
    let stream = tcp(addr, "RemotePairing").await?;
    let mut control = RemotePairingClient::new(RpPairingSocket::new(stream), host);
    control
        .attempt_pair_verify()
        .await
        .map_err(|e| format!("RemotePairing-Handshake: {e}"))?;
    control
        .validate_pairing(&mut rpf)
        .await
        .map_err(|e| format!("Kopplung abgelehnt (RPPairing-Datei ungültig?): {e:?}"))?;

    let port = control
        .create_tcp_listener()
        .await
        .map_err(|e| format!("Tunnel anfordern: {e}"))?;
    let mut taddr = addr;
    taddr.set_port(port);
    let tstream = tcp(taddr, "Tunnel").await?;
    let _ = tstream.set_nodelay(true);
    let tunnel = connect_tls_psk_tunnel_native(tstream, control.encryption_key())
        .await
        .map_err(|e| format!("Tunnel (TLS-PSK): {e}"))?;
    let client_ip = tunnel.info.client_address.parse().map_err(|e| format!("Tunnel-Adresse: {e}"))?;
    let server_ip = tunnel.info.server_address.parse().map_err(|e| format!("Tunnel-Adresse: {e}"))?;
    let rsd_port = tunnel.info.server_rsd_port;

    // Without this the stack sends 1220-byte segments although the tunnel carries 16000. The cap leaves
    // room for the TLS record, so that one packet also fits one segment of the connection below.
    let mss = (tunnel.info.mtu as usize).clamp(1280, 15900) - 60;
    let mut adapter = Adapter::new(Box::new(tunnel.into_inner()), client_ip, server_ip);
    adapter.set_mss(mss);
    let mut handle = adapter.to_async_handle();
    let rsd = handle.connect(rsd_port).await.map_err(|e| format!("RSD verbinden: {e}"))?;
    let handshake = RsdHandshake::new(rsd).await.map_err(|e| format!("RSD-Handshake: {e}"))?;
    Ok(RpTunnel { handle, handshake, _control: control })
}

impl RpTunnel {
    /// Connects to a "*.shim.remote" lockdown-style service and performs the RSD check-in.
    #[allow(dead_code)]
    pub async fn shim(&mut self, service: &str, label: &str) -> Result<Idevice, String> {
        let port = self
            .handshake
            .services
            .get(service)
            .map(|s| s.port)
            .ok_or_else(|| format!("Dienst {service} nicht im Tunnel verfügbar"))?;
        let stream = self.handle.connect(port).await.map_err(|e| format!("{service}: {e}"))?;
        let mut dev = Idevice::new(Box::new(stream), label);
        dev.rsd_checkin().await.map_err(|e| format!("{service} check-in: {e}"))?;
        Ok(dev)
    }
}

/// "1.2.3.4" / "fe80::1%5" + port → SocketAddr
pub fn sock(ip: &str, port: u16) -> Result<SocketAddr, String> {
    use std::net::{IpAddr, SocketAddrV6};
    let (a, scope) = match ip.split_once('%') {
        Some((a, s)) => (a, s.parse::<u32>().unwrap_or(0)),
        None => (ip, 0),
    };
    let ip: IpAddr = a.parse().map_err(|e| format!("IP {ip}: {e}"))?;
    Ok(match ip {
        IpAddr::V6(v6) => SocketAddr::V6(SocketAddrV6::new(v6, port, 0, scope)),
        v4 => SocketAddr::new(v4, port),
    })
}
