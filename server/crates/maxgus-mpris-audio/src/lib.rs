use async_trait::async_trait;
use bytes::Bytes;
use maxgus_mpris_core::{
    AudioBackend, AudioEvent, AudioSink, AudioSnapshot, AudioStream, CoreError, Result,
};
use rustfft::{num_complex::Complex, FftPlanner};
use serde::Deserialize;
use std::collections::HashMap;
use std::f32::consts::PI;
use std::process::Stdio;
use std::sync::{Arc, Mutex, RwLock};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, BufReader};
use tokio::process::Command;
use tokio::sync::broadcast;
use tokio::task::JoinHandle;
use tracing::{debug, warn};

/// Provider interface for on-demand real-time audio spectrum capture (PipeWire/PulseAudio FFT or cava).
#[async_trait]
pub trait SpectrumProvider: Send + Sync {
    async fn start(&self, band_count: usize, target_fps: u32) -> Result<()>;
    async fn stop(&self) -> Result<()>;
    fn subscribe(&self) -> broadcast::Receiver<Bytes>;
}

/// PipeWire (via `pipewire-pulse`) / PulseAudio system audio backend powered by `pactl --format=json`
/// and event-driven `pactl subscribe` notifications.
pub struct PulseAudioBackend {
    events_tx: broadcast::Sender<AudioEvent>,
    cached: Arc<RwLock<AudioSnapshot>>,
    _watcher: JoinHandle<()>,
}

impl PulseAudioBackend {
    pub async fn connect() -> Result<Self> {
        let (events_tx, _) = broadcast::channel(64);
        let initial = fetch_pactl_snapshot().await?;
        let cached = Arc::new(RwLock::new(initial));

        let cached_bg = cached.clone();
        let tx_bg = events_tx.clone();
        let watcher = tokio::spawn(async move {
            run_pactl_subscribe_loop(cached_bg, tx_bg).await;
        });

        Ok(Self {
            events_tx,
            cached,
            _watcher: watcher,
        })
    }

    async fn refresh_and_broadcast(&self) -> Result<AudioSnapshot> {
        let snap = fetch_pactl_snapshot().await?;
        *self.cached.write().expect("audio snapshot lock poisoned") = snap.clone();
        let _ = self.events_tx.send(AudioEvent::SnapshotUpdated(snap.clone()));
        Ok(snap)
    }
}

impl Drop for PulseAudioBackend {
    fn drop(&mut self) {
        self._watcher.abort();
    }
}

#[async_trait]
impl AudioBackend for PulseAudioBackend {
    async fn snapshot(&self) -> Result<AudioSnapshot> {
        match fetch_pactl_snapshot().await {
            Ok(snap) => {
                *self.cached.write().expect("audio snapshot lock poisoned") = snap.clone();
                Ok(snap)
            }
            Err(_) => Ok(self
                .cached
                .read()
                .expect("audio snapshot lock poisoned")
                .clone()),
        }
    }

    async fn set_sink_volume(&self, sink_id: Option<&str>, volume: f64) -> Result<()> {
        let target = sink_id.unwrap_or("@DEFAULT_SINK@");
        let pct = format!("{}%", (volume.clamp(0.0, 1.5) * 100.0).round() as u32);
        run_pactl(&["set-sink-volume", target, &pct]).await?;
        let _ = self.refresh_and_broadcast().await;
        Ok(())
    }

    async fn set_sink_mute(&self, sink_id: Option<&str>, muted: bool) -> Result<()> {
        let target = sink_id.unwrap_or("@DEFAULT_SINK@");
        let flag = if muted { "1" } else { "0" };
        run_pactl(&["set-sink-mute", target, flag]).await?;
        let _ = self.refresh_and_broadcast().await;
        Ok(())
    }

    async fn set_default_sink(&self, sink_id: &str) -> Result<()> {
        run_pactl(&["set-default-sink", sink_id]).await?;
        let _ = self.refresh_and_broadcast().await;
        Ok(())
    }

    async fn set_stream_volume(&self, stream_id: u32, volume: f64) -> Result<()> {
        let id = stream_id.to_string();
        let pct = format!("{}%", (volume.clamp(0.0, 1.5) * 100.0).round() as u32);
        run_pactl(&["set-sink-input-volume", &id, &pct]).await?;
        let _ = self.refresh_and_broadcast().await;
        Ok(())
    }

    async fn set_stream_mute(&self, stream_id: u32, muted: bool) -> Result<()> {
        let id = stream_id.to_string();
        let flag = if muted { "1" } else { "0" };
        run_pactl(&["set-sink-input-mute", &id, flag]).await?;
        let _ = self.refresh_and_broadcast().await;
        Ok(())
    }

    async fn move_stream_to_sink(&self, stream_id: u32, sink_id: &str) -> Result<()> {
        let id = stream_id.to_string();
        run_pactl(&["move-sink-input", &id, sink_id]).await?;
        let _ = self.refresh_and_broadcast().await;
        Ok(())
    }

    fn subscribe(&self) -> broadcast::Receiver<AudioEvent> {
        self.events_tx.subscribe()
    }
}

async fn run_pactl(args: &[&str]) -> Result<String> {
    let output = Command::new("pactl")
        .args(args)
        .output()
        .await
        .map_err(|e| CoreError::Backend(format!("failed to execute pactl: {e}")))?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(CoreError::Backend(format!(
            "pactl {:?} failed: {}",
            args,
            stderr.trim()
        )));
    }

    Ok(String::from_utf8_lossy(&output.stdout).into_owned())
}

async fn fetch_pactl_snapshot() -> Result<AudioSnapshot> {
    let default_sink = run_pactl(&["get-default-sink"])
        .await
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());

    let sinks_json = run_pactl(&["--format=json", "list", "sinks"]).await?;
    let streams_json = run_pactl(&["--format=json", "list", "sink-inputs"])
        .await
        .unwrap_or_else(|_| "[]".to_string());

    let (sinks, index_to_name) = parse_pactl_sinks_json(&sinks_json, default_sink.as_deref())?;
    let streams = parse_pactl_streams_json(&streams_json, &index_to_name)?;

    Ok(AudioSnapshot {
        sinks,
        default_sink_id: default_sink,
        streams,
    })
}

async fn run_pactl_subscribe_loop(
    cached: Arc<RwLock<AudioSnapshot>>,
    events_tx: broadcast::Sender<AudioEvent>,
) {
    loop {
        let child = Command::new("pactl")
            .arg("subscribe")
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true)
            .spawn();

        let Ok(mut child) = child else {
            tokio::time::sleep(Duration::from_secs(5)).await;
            continue;
        };

        let Some(stdout) = child.stdout.take() else {
            tokio::time::sleep(Duration::from_secs(5)).await;
            continue;
        };

        let mut lines = BufReader::new(stdout).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            if line.contains(" on sink ")
                || line.contains(" on sink-input ")
                || line.contains(" on server ")
            {
                if let Ok(snap) = fetch_pactl_snapshot().await {
                    *cached.write().expect("audio snapshot lock poisoned") = snap.clone();
                    let _ = events_tx.send(AudioEvent::SnapshotUpdated(snap));
                }
            }
        }

        let _ = child.wait().await;
        tokio::time::sleep(Duration::from_secs(2)).await;
    }
}

#[derive(Debug, Deserialize)]
struct PactlVolumeChannel {
    #[serde(default)]
    value_percent: String,
}

#[derive(Debug, Deserialize)]
struct PactlSink {
    index: u32,
    name: String,
    #[serde(default)]
    description: String,
    #[serde(default)]
    mute: bool,
    #[serde(default)]
    volume: HashMap<String, PactlVolumeChannel>,
    #[serde(default)]
    active_port: Option<String>,
    #[serde(default)]
    properties: HashMap<String, String>,
}

#[derive(Debug, Deserialize)]
struct PactlSinkInput {
    index: u32,
    sink: u32,
    #[serde(default)]
    mute: bool,
    #[serde(default)]
    volume: HashMap<String, PactlVolumeChannel>,
    #[serde(default)]
    properties: HashMap<String, String>,
}

pub fn parse_pactl_sinks_json(
    json: &str,
    default_sink_name: Option<&str>,
) -> Result<(Vec<AudioSink>, HashMap<u32, String>)> {
    let raw: Vec<PactlSink> = serde_json::from_str(json)
        .map_err(|e| CoreError::Backend(format!("failed to parse pactl sinks JSON: {e}")))?;

    let mut index_map = HashMap::new();
    let mut sinks = Vec::with_capacity(raw.len());

    for s in raw {
        index_map.insert(s.index, s.name.clone());
        let volume = average_volume(&s.volume);
        let is_default = default_sink_name == Some(s.name.as_str());
        let icon_hint = infer_sink_icon(&s.name, &s.description, s.active_port.as_deref(), &s.properties);

        sinks.push(AudioSink {
            sink_id: s.name,
            description: if s.description.is_empty() {
                "Audio Output".to_string()
            } else {
                s.description
            },
            active_port: s.active_port,
            icon_hint: Some(icon_hint.to_string()),
            volume,
            muted: s.mute,
            is_default,
            available: true,
        });
    }

    Ok((sinks, index_map))
}

pub fn parse_pactl_streams_json(
    json: &str,
    sink_index_to_name: &HashMap<u32, String>,
) -> Result<Vec<AudioStream>> {
    let raw: Vec<PactlSinkInput> = serde_json::from_str(json)
        .map_err(|e| CoreError::Backend(format!("failed to parse pactl sink-inputs JSON: {e}")))?;

    let streams = raw
        .into_iter()
        .map(|s| {
            let app_name = s
                .properties
                .get("application.name")
                .cloned()
                .unwrap_or_else(|| "Unknown App".to_string());
            let media_name = s
                .properties
                .get("media.name")
                .cloned()
                .unwrap_or_default();
            let sink_id = sink_index_to_name
                .get(&s.sink)
                .cloned()
                .unwrap_or_else(|| s.sink.to_string());

            AudioStream {
                stream_id: s.index,
                app_name,
                media_name,
                sink_id,
                volume: average_volume(&s.volume),
                muted: s.mute,
            }
        })
        .collect();

    Ok(streams)
}

fn average_volume(channels: &HashMap<String, PactlVolumeChannel>) -> f64 {
    if channels.is_empty() {
        return 0.0;
    }
    let mut sum = 0.0;
    let mut count = 0usize;
    for ch in channels.values() {
        let trimmed = ch.value_percent.trim().trim_end_matches('%');
        if let Ok(pct) = trimmed.parse::<f64>() {
            sum += pct / 100.0;
            count += 1;
        }
    }
    if count == 0 {
        0.0
    } else {
        (sum / count as f64).clamp(0.0, 1.5)
    }
}

fn infer_sink_icon(
    name: &str,
    desc: &str,
    port: Option<&str>,
    props: &HashMap<String, String>,
) -> &'static str {
    let combined = format!(
        "{} {} {} {}",
        name.to_lowercase(),
        desc.to_lowercase(),
        port.unwrap_or("").to_lowercase(),
        props
            .get("device.icon_name")
            .map(|s| s.to_lowercase())
            .unwrap_or_default()
    );
    if combined.contains("headphone") || combined.contains("headset") {
        "headphones"
    } else if combined.contains("bluez") || combined.contains("bluetooth") {
        "bluetooth"
    } else if combined.contains("hdmi") || combined.contains("displayport") {
        "hdmi"
    } else {
        "speakers"
    }
}

// ============================================================================
// On-Demand Pure-Rust FFT Spectrum Provider (parec + rustfft)
// ============================================================================

/// Captures the default monitor sink via `parec` and extracts logarithmic frequency bands via `rustfft`.
pub struct FftSpectrumProvider {
    tx: broadcast::Sender<Bytes>,
    worker: Mutex<Option<JoinHandle<()>>>,
}

impl Default for FftSpectrumProvider {
    fn default() -> Self {
        Self::new()
    }
}

impl FftSpectrumProvider {
    pub fn new() -> Self {
        let (tx, _) = broadcast::channel(64);
        Self {
            tx,
            worker: Mutex::new(None),
        }
    }
}

#[async_trait]
impl SpectrumProvider for FftSpectrumProvider {
    async fn start(&self, band_count: usize, target_fps: u32) -> Result<()> {
        let mut guard = self.worker.lock().expect("spectrum worker lock poisoned");
        if guard.is_some() {
            return Ok(());
        }

        let tx = self.tx.clone();
        let bands = band_count.clamp(8, 64);
        let fps = target_fps.clamp(10, 60);

        let handle = tokio::spawn(async move {
            run_fft_capture_loop(bands, fps, tx).await;
        });
        *guard = Some(handle);
        Ok(())
    }

    async fn stop(&self) -> Result<()> {
        let mut guard = self.worker.lock().expect("spectrum worker lock poisoned");
        if let Some(handle) = guard.take() {
            handle.abort();
        }
        Ok(())
    }

    fn subscribe(&self) -> broadcast::Receiver<Bytes> {
        self.tx.subscribe()
    }
}

async fn run_fft_capture_loop(band_count: usize, target_fps: u32, tx: broadcast::Sender<Bytes>) {
    const SAMPLE_RATE: usize = 44_100;
    const FFT_SIZE: usize = 1024;
    let hop_samples = (SAMPLE_RATE / target_fps as usize).clamp(256, FFT_SIZE);

    let child = Command::new("parec")
        .args([
            "--raw",
            "--format=float32le",
            "--rate=44100",
            "--channels=1",
            "--device=@DEFAULT_MONITOR@",
            "--latency-msec=25",
        ])
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn();

    let Ok(mut child) = child else {
        warn!("parec unavailable; FFT spectrum capture disabled");
        return;
    };
    let Some(mut stdout) = child.stdout.take() else {
        return;
    };

    let mut planner = FftPlanner::<f32>::new();
    let fft = planner.plan_fft_forward(FFT_SIZE);
    let hann: Vec<f32> = (0..FFT_SIZE)
        .map(|i| 0.5 * (1.0 - (2.0 * PI * i as f32 / (FFT_SIZE - 1) as f32).cos()))
        .collect();

    let mut ring = vec![0.0f32; FFT_SIZE];
    let mut raw_buf = vec![0u8; hop_samples * 4];
    let mut smooth = vec![0.0f32; band_count];
    let mut complex_buf = vec![Complex::new(0.0f32, 0.0f32); FFT_SIZE];

    while stdout.read_exact(&mut raw_buf).await.is_ok() {
        ring.rotate_left(hop_samples);
        let offset = FFT_SIZE - hop_samples;
        for (i, chunk) in raw_buf.chunks_exact(4).enumerate() {
            ring[offset + i] = f32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]);
        }

        for i in 0..FFT_SIZE {
            complex_buf[i] = Complex::new(ring[i] * hann[i], 0.0);
        }
        fft.process(&mut complex_buf);

        let bands = compute_log_bands(&complex_buf[..FFT_SIZE / 2], SAMPLE_RATE as f32, FFT_SIZE, band_count, &mut smooth);
        if tx.send(Bytes::from(bands)).is_err() {
            debug!("no spectrum subscribers left");
        }
    }
}

pub fn compute_log_bands(
    half_spectrum: &[Complex<f32>],
    sample_rate: f32,
    fft_size: usize,
    band_count: usize,
    smooth: &mut [f32],
) -> Vec<u8> {
    let min_freq = 40.0f32;
    let max_freq = 16_000.0f32;
    let bin_hz = sample_rate / fft_size as f32;
    let max_bin = half_spectrum.len().saturating_sub(1);

    let mut out = vec![0u8; band_count];
    for (b, slot) in out.iter_mut().enumerate() {
        let f0 = min_freq * (max_freq / min_freq).powf(b as f32 / band_count as f32);
        let f1 = min_freq * (max_freq / min_freq).powf((b + 1) as f32 / band_count as f32);
        let start = ((f0 / bin_hz).floor() as usize).clamp(1, max_bin);
        let end = ((f1 / bin_hz).ceil() as usize).clamp(start, max_bin);

        let mut energy = 0.0f32;
        for bin in &half_spectrum[start..=end] {
            energy += bin.norm();
        }
        let avg = energy / ((end - start + 1) as f32 * fft_size as f32 * 0.15);
        let db_norm = (1.0 + avg * 18.0).ln() / (1.0 + 18.0f32).ln();
        let target = db_norm.clamp(0.0, 1.0);

        let prev = smooth[b];
        let next = if target > prev {
            prev * 0.35 + target * 0.65
        } else {
            prev * 0.78 + target * 0.22
        };
        smooth[b] = next;
        *slot = (next * 255.0).round().clamp(0.0, 255.0) as u8;
    }

    out
}

// ============================================================================
// Mock Audio & Spectrum Backends (for macOS testing & `--mock` mode)
// ============================================================================

pub struct MockAudioBackend {
    snapshot: RwLock<AudioSnapshot>,
    events_tx: broadcast::Sender<AudioEvent>,
}

impl Default for MockAudioBackend {
    fn default() -> Self {
        Self::new()
    }
}

impl MockAudioBackend {
    pub fn new() -> Self {
        let (events_tx, _) = broadcast::channel(64);
        let snapshot = AudioSnapshot {
            sinks: vec![
                AudioSink {
                    sink_id: "alsa_output.usb-dac.analog-stereo".into(),
                    description: "USB DAC Headphones".into(),
                    active_port: Some("analog-output-headphones".into()),
                    icon_hint: Some("headphones".into()),
                    volume: 0.72,
                    muted: false,
                    is_default: true,
                    available: true,
                },
                AudioSink {
                    sink_id: "alsa_output.pci-speakers.analog-stereo".into(),
                    description: "Desktop Studio Monitors".into(),
                    active_port: Some("analog-output-lineout".into()),
                    icon_hint: Some("speakers".into()),
                    volume: 0.55,
                    muted: false,
                    is_default: false,
                    available: true,
                },
                AudioSink {
                    sink_id: "bluez_output.wh1000xm5".into(),
                    description: "WH-1000XM5 Bluetooth".into(),
                    active_port: Some("headset-output".into()),
                    icon_hint: Some("bluetooth".into()),
                    volume: 0.65,
                    muted: false,
                    is_default: false,
                    available: true,
                },
            ],
            default_sink_id: Some("alsa_output.usb-dac.analog-stereo".into()),
            streams: vec![
                AudioStream {
                    stream_id: 101,
                    app_name: "Spotify".into(),
                    media_name: "Midnight City".into(),
                    sink_id: "alsa_output.usb-dac.analog-stereo".into(),
                    volume: 0.90,
                    muted: false,
                },
                AudioStream {
                    stream_id: 102,
                    app_name: "Firefox".into(),
                    media_name: "YouTube".into(),
                    sink_id: "alsa_output.usb-dac.analog-stereo".into(),
                    volume: 0.75,
                    muted: false,
                },
            ],
        };

        Self {
            snapshot: RwLock::new(snapshot),
            events_tx,
        }
    }

    fn broadcast_current(&self) {
        let snap = self
            .snapshot
            .read()
            .expect("mock audio lock poisoned")
            .clone();
        let _ = self.events_tx.send(AudioEvent::SnapshotUpdated(snap));
    }
}

#[async_trait]
impl AudioBackend for MockAudioBackend {
    async fn snapshot(&self) -> Result<AudioSnapshot> {
        Ok(self
            .snapshot
            .read()
            .expect("mock audio lock poisoned")
            .clone())
    }

    async fn set_sink_volume(&self, sink_id: Option<&str>, volume: f64) -> Result<()> {
        {
            let mut snap = self.snapshot.write().expect("mock audio lock poisoned");
            let target_id = sink_id
                .map(String::from)
                .or_else(|| snap.default_sink_id.clone())
                .ok_or_else(|| CoreError::SinkNotFound("default".into()))?;
            let sink = snap
                .sinks
                .iter_mut()
                .find(|s| s.sink_id == target_id)
                .ok_or(CoreError::SinkNotFound(target_id))?;
            sink.volume = volume.clamp(0.0, 1.5);
        }
        self.broadcast_current();
        Ok(())
    }

    async fn set_sink_mute(&self, sink_id: Option<&str>, muted: bool) -> Result<()> {
        {
            let mut snap = self.snapshot.write().expect("mock audio lock poisoned");
            let target_id = sink_id
                .map(String::from)
                .or_else(|| snap.default_sink_id.clone())
                .ok_or_else(|| CoreError::SinkNotFound("default".into()))?;
            let sink = snap
                .sinks
                .iter_mut()
                .find(|s| s.sink_id == target_id)
                .ok_or(CoreError::SinkNotFound(target_id))?;
            sink.muted = muted;
        }
        self.broadcast_current();
        Ok(())
    }

    async fn set_default_sink(&self, sink_id: &str) -> Result<()> {
        {
            let mut snap = self.snapshot.write().expect("mock audio lock poisoned");
            if !snap.sinks.iter().any(|s| s.sink_id == sink_id) {
                return Err(CoreError::SinkNotFound(sink_id.to_string()));
            }
            snap.default_sink_id = Some(sink_id.to_string());
            for s in &mut snap.sinks {
                s.is_default = s.sink_id == sink_id;
            }
        }
        self.broadcast_current();
        Ok(())
    }

    async fn set_stream_volume(&self, stream_id: u32, volume: f64) -> Result<()> {
        {
            let mut snap = self.snapshot.write().expect("mock audio lock poisoned");
            let stream = snap
                .streams
                .iter_mut()
                .find(|s| s.stream_id == stream_id)
                .ok_or(CoreError::StreamNotFound(stream_id))?;
            stream.volume = volume.clamp(0.0, 1.5);
        }
        self.broadcast_current();
        Ok(())
    }

    async fn set_stream_mute(&self, stream_id: u32, muted: bool) -> Result<()> {
        {
            let mut snap = self.snapshot.write().expect("mock audio lock poisoned");
            let stream = snap
                .streams
                .iter_mut()
                .find(|s| s.stream_id == stream_id)
                .ok_or(CoreError::StreamNotFound(stream_id))?;
            stream.muted = muted;
        }
        self.broadcast_current();
        Ok(())
    }

    async fn move_stream_to_sink(&self, stream_id: u32, sink_id: &str) -> Result<()> {
        {
            let mut snap = self.snapshot.write().expect("mock audio lock poisoned");
            if !snap.sinks.iter().any(|s| s.sink_id == sink_id) {
                return Err(CoreError::SinkNotFound(sink_id.to_string()));
            }
            let stream = snap
                .streams
                .iter_mut()
                .find(|s| s.stream_id == stream_id)
                .ok_or(CoreError::StreamNotFound(stream_id))?;
            stream.sink_id = sink_id.to_string();
        }
        self.broadcast_current();
        Ok(())
    }

    fn subscribe(&self) -> broadcast::Receiver<AudioEvent> {
        self.events_tx.subscribe()
    }
}

/// Generates smooth synthetic Cava-style spectrum frames when running in `--mock` mode.
pub struct MockSpectrumProvider {
    tx: broadcast::Sender<Bytes>,
    worker: Mutex<Option<JoinHandle<()>>>,
}

impl Default for MockSpectrumProvider {
    fn default() -> Self {
        Self::new()
    }
}

impl MockSpectrumProvider {
    pub fn new() -> Self {
        let (tx, _) = broadcast::channel(64);
        Self {
            tx,
            worker: Mutex::new(None),
        }
    }
}

#[async_trait]
impl SpectrumProvider for MockSpectrumProvider {
    async fn start(&self, band_count: usize, target_fps: u32) -> Result<()> {
        let mut guard = self.worker.lock().expect("mock spectrum lock poisoned");
        if guard.is_some() {
            return Ok(());
        }
        let tx = self.tx.clone();
        let bands = band_count.clamp(8, 64);
        let interval = Duration::from_millis((1000 / target_fps.clamp(10, 60)) as u64);
        let handle = tokio::spawn(async move {
            let mut tick = tokio::time::interval(interval);
            let mut t = 0.0f32;
            loop {
                tick.tick().await;
                t += 0.14;
                let frame: Vec<u8> = (0..bands)
                    .map(|i| {
                        let norm_i = i as f32 / bands as f32;
                        let bass = (1.0 - norm_i * 0.65).max(0.2);
                        let wave = 0.5
                            + 0.32 * (t * 1.7 + norm_i * 5.0).sin()
                            + 0.18 * (t * 3.1 - norm_i * 9.0).cos();
                        (wave * bass * 240.0).clamp(8.0, 255.0) as u8
                    })
                    .collect();
                let _ = tx.send(Bytes::from(frame));
            }
        });
        *guard = Some(handle);
        Ok(())
    }

    async fn stop(&self) -> Result<()> {
        let mut guard = self.worker.lock().expect("mock spectrum lock poisoned");
        if let Some(handle) = guard.take() {
            handle.abort();
        }
        Ok(())
    }

    fn subscribe(&self) -> broadcast::Receiver<Bytes> {
        self.tx.subscribe()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_pactl_json_sinks_and_streams() {
        let sinks_json = r#"[
            {
                "index": 42,
                "name": "alsa_output.usb-dac.analog-stereo",
                "description": "USB DAC Headphones",
                "mute": false,
                "active_port": "analog-output-headphones",
                "volume": {
                    "front-left": { "value_percent": "75%" },
                    "front-right": { "value_percent": "75%" }
                },
                "properties": {}
            }
        ]"#;

        let streams_json = r#"[
            {
                "index": 99,
                "sink": 42,
                "mute": true,
                "volume": {
                    "front-left": { "value_percent": "50%" }
                },
                "properties": {
                    "application.name": "Firefox",
                    "media.name": "Lofi Stream"
                }
            }
        ]"#;

        let (sinks, map) =
            parse_pactl_sinks_json(sinks_json, Some("alsa_output.usb-dac.analog-stereo")).unwrap();
        assert_eq!(sinks.len(), 1);
        assert!(sinks[0].is_default);
        assert_eq!(sinks[0].icon_hint.as_deref(), Some("headphones"));
        assert!((sinks[0].volume - 0.75).abs() < 0.01);

        let streams = parse_pactl_streams_json(streams_json, &map).unwrap();
        assert_eq!(streams.len(), 1);
        assert_eq!(streams[0].app_name, "Firefox");
        assert_eq!(streams[0].sink_id, "alsa_output.usb-dac.analog-stereo");
        assert!(streams[0].muted);
    }

    #[test]
    fn compute_fft_log_bands_produces_bounded_u8() {
        let spectrum = vec![Complex::new(10.0f32, 5.0f32); 512];
        let mut smooth = vec![0.0f32; 24];
        let bands = compute_log_bands(&spectrum, 44_100.0, 1024, 24, &mut smooth);
        assert_eq!(bands.len(), 24);
        assert!(bands.iter().any(|&v| v > 0));
    }
}
