pub mod art;
pub mod control;
pub mod identity;
pub mod mdns;
pub mod pairing;
pub mod proto;
pub mod server;

pub const DEFAULT_PORT: u16 = 9876;
pub const MDNS_SERVICE_TYPE: &str = "_maxgus-mpris._tcp.local.";
