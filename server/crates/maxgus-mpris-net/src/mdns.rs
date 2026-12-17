use anyhow::{Context, Result};
use mdns_sd::{ServiceDaemon, ServiceInfo};
use std::collections::HashMap;
use tracing::{info, warn};

use crate::MDNS_SERVICE_TYPE;

/// Advertises `_maxgus-mpris._tcp.local.` via mDNS so macOS clients can auto-discover the server.
pub struct MdnsAdvertiser {
    daemon: ServiceDaemon,
    fullname: String,
}

impl MdnsAdvertiser {
    pub fn start(instance_name: &str, hostname: &str, port: u16, server_id: &str) -> Result<Self> {
        let daemon = ServiceDaemon::new().context("failed to start mDNS daemon")?;

        let host_label = if hostname.ends_with(".local.") {
            hostname.to_string()
        } else if hostname.ends_with(".local") {
            format!("{hostname}.")
        } else {
            format!("{hostname}.local.")
        };

        let mut props = HashMap::new();
        props.insert("proto".to_string(), "1".to_string());
        props.insert("host".to_string(), hostname.to_string());
        props.insert("id".to_string(), server_id.to_string());

        let service_info = ServiceInfo::new(
            MDNS_SERVICE_TYPE,
            instance_name,
            &host_label,
            (),
            port,
            props,
        )
        .context("failed to create mDNS ServiceInfo")?
        .enable_addr_auto();

        let fullname = service_info.get_fullname().to_string();
        daemon
            .register(service_info)
            .context("failed to register mDNS service")?;

        info!(
            service = %fullname,
            port,
            "mDNS service advertised"
        );
        Ok(Self { daemon, fullname })
    }

    pub fn shutdown(self) {
        if let Err(err) = self.daemon.unregister(&self.fullname) {
            warn!(error = %err, "failed to unregister mDNS service");
        }
        let _ = self.daemon.shutdown();
    }
}
