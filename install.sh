#!/usr/bin/env bash
set -euo pipefail

# PiCam CO2 Monitor - Full Provisioning Installer
# Target: Debian 13 (Trixie) aarch64 on Raspberry Pi Zero 2 W
# Features: AP-only (wlan0), LAN allowed, MJPEG stream on :8080, web HUD on :80

SSID="PiCam-CO2"
PASSPHRASE="PiCam123"
COUNTRY="NL"
CHANNEL="6"
WLAN_IF="wlan0"
AP_IP="192.168.4.1"
AP_CIDR="24"
DHCP_START="192.168.4.50"
DHCP_END="192.168.4.150"
DHCP_LEASE="12h"
VENV="/home/admin/scd41-env"

WIDTH=1280
HEIGHT=720
FPS=15

require_root() {
  if [[ $EUID -ne 0 ]]; then
    echo "Run as root: sudo $0"
    exit 1
  fi
}

pkg_install() {
  apt-get update -y
  apt-get install -y --no-install-recommends \
    hostapd dnsmasq lighttpd python3 python3-venv python3-pip rpicam-apps rfkill
}

unmanage_wlan0() {
  mkdir -p /etc/NetworkManager/conf.d
  cat >/etc/NetworkManager/conf.d/unmanaged-wlan0.conf <<EOF
[keyfile]
unmanaged-devices=interface-name:${WLAN_IF}
EOF
  systemctl reload NetworkManager || true
}

static_ip_oneshot() {
  cat >/usr/local/sbin/wlan0-ap-static.sh <<'EOSH'
#!/usr/bin/env bash
set -e
ip link set WLAN_IF down || true
ip addr flush dev WLAN_IF || true
ip addr add AP_IP/AP_CIDR dev WLAN_IF
ip link set WLAN_IF up
exit 0
EOSH
  sed -i "s/WLAN_IF/${WLAN_IF}/g" /usr/local/sbin/wlan0-ap-static.sh
  sed -i "s/AP_IP/${AP_IP}/g" /usr/local/sbin/wlan0-ap-static.sh
  sed -i "s/AP_CIDR/${AP_CIDR}/g" /usr/local/sbin/wlan0-ap-static.sh
  chmod +x /usr/local/sbin/wlan0-ap-static.sh

  cat >/etc/systemd/system/wlan0-ap-static.service <<EOF
[Unit]
Description=Configure static IP on ${WLAN_IF} for AP mode
After=network.target NetworkManager.service
Before=hostapd.service dnsmasq.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/wlan0-ap-static.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
  systemctl enable wlan0-ap-static
}

configure_dnsmasq() {
  if [[ -f /etc/dnsmasq.conf && ! -f /etc/dnsmasq.conf.backup ]]; then
    mv /etc/dnsmasq.conf /etc/dnsmasq.conf.backup
  fi
  cat >/etc/dnsmasq.conf <<EOF
# PiCam AP - dnsmasq
interface=${WLAN_IF}
bind-interfaces
dhcp-range=${DHCP_START},${DHCP_END},255.255.255.0,${DHCP_LEASE}
domain-needed
bogus-priv
no-resolv
EOF
}

configure_hostapd() {
  mkdir -p /etc/hostapd
  cat >/etc/hostapd/hostapd.conf <<EOF
# PiCam AP - hostapd
country_code=${COUNTRY}
interface=${WLAN_IF}
driver=nl80211
ssid=${SSID}
hw_mode=g
channel=${CHANNEL}
ieee80211n=1
wmm_enabled=1
auth_algs=1
ignore_broadcast_ssid=0

wpa=2
wpa_passphrase=${PASSPHRASE}
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
EOF

  if grep -q "^#DAEMON_CONF" /etc/default/hostapd; then
    sed -i 's|^#DAEMON_CONF=.*|DAEMON_CONF="/etc/hostapd/hostapd.conf"|' /etc/default/hostapd
  elif grep -q "^DAEMON_CONF" /etc/default/hostapd; then
    sed -i 's|^DAEMON_CONF=.*|DAEMON_CONF="/etc/hostapd/hostapd.conf"|' /etc/default/hostapd
  else
    echo 'DAEMON_CONF="/etc/hostapd/hostapd.conf"' >> /etc/default/hostapd
  fi

  mkdir -p /etc/systemd/system/dnsmasq.service.d /etc/systemd/system/hostapd.service.d
  cat >/etc/systemd/system/dnsmasq.service.d/10-wlan0-ap.conf <<EOF
[Unit]
After=wlan0-ap-static.service
Requires=wlan0-ap-static.service
EOF
  cat >/etc/systemd/system/hostapd.service.d/10-wlan0-ap.conf <<EOF
[Unit]
After=wlan0-ap-static.service
Requires=wlan0-ap-static.service
EOF

  systemctl unmask hostapd || true
  systemctl enable dnsmasq hostapd
}

deploy_web() {
  cat >/var/www/html/index.html <<'HTML'
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>PiCam CO₂ Monitor</title>
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <style>
    :root { --bg:#111; --fg:#eee; --panel-bg:rgba(0,0,0,.6); --panel-br:12px; }
    *{box-sizing:border-box}
    html,body{margin:0;padding:0;background:var(--bg);color:var(--fg);font-family:system-ui,Arial,Helvetica,sans-serif}
    .wrap{min-height:100vh;display:flex;align-items:center;justify-content:center;padding:0}
    .stage{position:relative;max-width:100%;width:100%}
    .stage img{width:100%;height:auto;display:block;background:#000}
    .hud{
      position:absolute; top:10px; left:10px;
      background:var(--panel-bg); color:#fff; padding:10px 12px;
      border-radius:var(--panel-br); font-size:14px; line-height:1.3; white-space:pre-line;
      backdrop-filter: blur(2px);
      min-width: 140px;
    }
    .hud .title{font-weight:600;margin-bottom:4px;font-size:13px;opacity:.9}
  </style>
</head>
<body>
  <div class="wrap">
    <div class="stage">
      <img id="camstream" src="" alt="PiCam Stream">
      <div class="hud" id="hud">
        <div class="title">Sensors</div>
        <div id="hud-lines">Loading…</div>
      </div>
    </div>
  </div>
  <script>
    const host = window.location.hostname;
    document.getElementById("camstream").src = `http://${host}:8080/stream.mjpg`;
    const HUD = document.getElementById('hud-lines');
    async function refresh() {
      try {
        const r = await fetch('/sensors.json', {cache:'no-store'});
        if (!r.ok) throw new Error('HTTP '+r.status);
        const j = await r.json();
        const lines = [];
        if (j.co2_ppm !== null)   lines.push(`CO₂:   ${Math.round(j.co2_ppm)} ppm${j.co2_ppm<=800?' (Good)':j.co2_ppm<=1200?' (OK)':j.co2_ppm<=2000?' (Bad)':' (Very Bad)'}`);
        if (j.scd_temp_c !== null) lines.push(`Temp:  ${j.scd_temp_c.toFixed(2)} °C`);
        if (j.humidity_pct !== null) lines.push(`Humid: ${j.humidity_pct.toFixed(2)} %`);
        if (j.cpu_temp_c !== null) lines.push(`CPU:   ${j.cpu_temp_c.toFixed(2)} °C`);
        HUD.textContent = lines.length ? lines.join('\n') : 'No sensor data';
      } catch (e) {
        HUD.textContent = 'Waiting for sensor…';
      }
    }
    refresh();
    setInterval(refresh, 5000);
  </script>
</body>
</html>
HTML
  systemctl enable lighttpd
  systemctl restart lighttpd
}

deploy_sensors() {
  # Python venv (idempotent)
  if [[ ! -d "${VENV}" ]]; then
    python3 -m venv "${VENV}"
    "${VENV}/bin/python" -m pip install --upgrade pip
    "${VENV}/bin/pip" install smbus2
    chown -R admin:admin "${VENV}" || true
  fi

  # Sensor daemon
  cat >/usr/local/bin/picam_sensors.py <<'PY'
#!/usr/bin/env python3
import json, os, time, subprocess
from datetime import datetime, timezone
from smbus2 import SMBus, i2c_msg

OUT_JSON = "/var/www/html/sensors.json"
INTERVAL = 5
I2C_BUS = 1
SCD41_ADDR = 0x62

def crc8(data: bytes) -> int:
    crc = 0xFF
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = ((crc << 1) ^ 0x31) & 0xFF if (crc & 0x80) else ((crc << 1) & 0xFF)
    return crc

def write_cmd(bus: SMBus, cmd: int):
    bus.write_i2c_block_data(SCD41_ADDR, (cmd >> 8) & 0xFF, [cmd & 0xFF])

def read_words(bus: SMBus, n_words: int, delay_s: float = 0.0):
    if delay_s: time.sleep(delay_s)
    read = i2c_msg.read(SCD41_ADDR, n_words * 3)
    bus.i2c_rdwr(read)
    data = bytes(read)
    out = []
    for i in range(0, len(data), 3):
        word = data[i:i+2]
        c = data[i+2]
        if c != crc8(word):
            raise IOError("SCD41 CRC mismatch")
        out.append(int.from_bytes(word, "big"))
    return out

def start_periodic(bus: SMBus): write_cmd(bus, 0x21B1)
def stop_periodic(bus: SMBus):  write_cmd(bus, 0x3F86)

def read_measurement(bus: SMBus):
    write_cmd(bus, 0xEC05)
    vals = read_words(bus, 3, delay_s=0.001)
    co2_raw, t_raw, rh_raw = vals
    co2 = float(co2_raw)
    temp_c = -45.0 + 175.0 * (t_raw / 65535.0)
    rh = 100.0 * (rh_raw / 65535.0)
    return co2, temp_c, rh

def cpu_temp():
    try:
        out = subprocess.check_output(["vcgencmd", "measure_temp"]).decode().strip()
        return float(out.replace("temp=","").replace("'C",""))
    except Exception:
        try:
            with open("/sys/class/thermal/thermal_zone0/temp","r") as f:
                return int(f.read().strip())/1000
        except Exception:
            return None

def main():
    os.makedirs(os.path.dirname(OUT_JSON), exist_ok=True)
    with SMBus(I2C_BUS) as bus:
        try: stop_periodic(bus)
        except Exception: pass
        time.sleep(0.5)
        start_periodic(bus)
        warm = 12
        while True:
            data = {
                "timestamp": datetime.now(timezone.utc).isoformat(),
                "cpu_temp_c": cpu_temp(),
                "co2_ppm": None,
                "scd_temp_c": None,
                "humidity_pct": None,
            }
            try:
                co2, t, rh = read_measurement(bus)
                data["co2_ppm"] = round(co2, 1)
                data["scd_temp_c"] = round(t, 2)
                data["humidity_pct"] = round(rh, 2)
            except Exception:
                pass
            parts = []
            if data["co2_ppm"] is not None:
                tag = "Good" if data["co2_ppm"]<=800 else "OK" if data["co2_ppm"]<=1200 else "Bad" if data["co2_ppm"]<=2000 else "Very Bad"
                parts.append(f"CO₂: {data['co2_ppm']:.0f} ppm ({tag})")
            if data["scd_temp_c"] is not None: parts.append(f"Temp: {data['scd_temp_c']:.2f} °C")
            if data["humidity_pct"] is not None: parts.append(f"Humid: {data['humidity_pct']:.2f} %")
            if data["cpu_temp_c"] is not None: parts.append(f"CPU: {data['cpu_temp_c']:.2f} °C")
            data["overlay_text"] = " | ".join(parts) if parts else "No sensor data"
            tmp = OUT_JSON + ".tmp"
            with open(tmp, "w") as f: json.dump(data, f)
            os.replace(tmp, OUT_JSON)
            time.sleep(INTERVAL if warm<=0 else 1.0); warm = max(0, warm-1)

if __name__ == "__main__":
    main()
PY
  chmod +x /usr/local/bin/picam_sensors.py
  cat >/etc/systemd/system/picam-sensors.service <<EOF
[Unit]
Description=PiCam Sensors (SCD4x + CPU) -> /var/www/html/sensors.json
After=network.target

[Service]
ExecStart=${VENV}/bin/python /usr/local/bin/picam_sensors.py
Restart=always
RestartSec=2
WorkingDirectory=/home/admin

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now picam-sensors
}

deploy_camera() {
  # Minimal Python MJPEG server fed by rpicam-vid
  cat >/usr/local/bin/picam_mjpeg_server.py <<'PY'
#!/usr/bin/env python3
import io, os, sys, subprocess, threading, time
from http.server import BaseHTTPRequestHandler, HTTPServer
from socketserver import ThreadingMixIn

WIDTH = int(os.environ.get("PICAM_WIDTH", "1280"))
HEIGHT = int(os.environ.get("PICAM_HEIGHT", "720"))
FPS = int(os.environ.get("PICAM_FPS", "15"))
PORT = int(os.environ.get("PICAM_PORT", "8080"))
ORIENTATION = os.environ.get("PICAM_ORIENTATION", "normal")  # normal|vflip|hflip|both

cmd = ["rpicam-vid","--codec","mjpeg","--inline","--width",str(WIDTH),"--height",str(HEIGHT),
       "--framerate",str(FPS),"-t","0","-o","-"]
if ORIENTATION in ("vflip","both"): cmd += ["--vflip"]
if ORIENTATION in ("hflip","both"): cmd += ["--hflip"]
proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, bufsize=0)

latest_jpeg = None
lock = threading.Lock()

def reader():
    global latest_jpeg
    buf = bytearray(); SOI=b"\xff\xd8"; EOI=b"\xff\xd9"
    while True:
        chunk = proc.stdout.read(4096)
        if not chunk: time.sleep(0.01); continue
        buf.extend(chunk)
        while True:
            s = buf.find(SOI)
            if s < 0:
                if len(buf)>2*1024*1024: del buf[:len(buf)-1024*1024]
                break
            e = buf.find(EOI, s+2)
            if e < 0:
                if s>0: del buf[:s]
                break
            frame = bytes(buf[s:e+2])
            with lock: latest_jpeg = frame
            del buf[:e+2]

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path in ("/", "/index.html"):
            self.send_response(200)
            self.send_header("Content-Type","text/html; charset=utf-8")
            self.end_headers()
            self.wfile.write(b"<!doctype html><html><body style='margin:0;background:#000'><img src='/stream.mjpg' style='width:100%'/></body></html>")
            return
        if self.path.startswith("/stream.mjpg"):
            self.send_response(200)
            boundary="FRAME"
            self.send_header("Age","0")
            self.send_header("Cache-Control","no-cache, private")
            self.send_header("Pragma","no-cache")
            self.send_header("Content-Type",f"multipart/x-mixed-replace; boundary=--{boundary}")
            self.end_headers()
            try:
                while True:
                    with lock: frame = latest_jpeg
                    if frame:
                        self.wfile.write(bytes(f"--{boundary}\r\n","ascii"))
                        self.wfile.write(b"Content-Type: image/jpeg\r\n")
                        self.wfile.write(bytes(f"Content-Length: {len(frame)}\r\n\r\n","ascii"))
                        self.wfile.write(frame); self.wfile.write(b"\r\n")
                        time.sleep(1.0/max(1,FPS))
                    else:
                        time.sleep(0.05)
            except (BrokenPipeError, ConnectionResetError):
                pass
            return
        self.send_response(404); self.end_headers()
    def log_message(self, fmt, *args):
        sys.stderr.write("%s - - [%s] %s\n" % (self.client_address[0], self.log_date_time_string(), fmt%args))

class ThreadedHTTPServer(ThreadingMixIn, HTTPServer):
    daemon_threads=True; allow_reuse_address=True

if __name__=="__main__":
    t = threading.Thread(target=reader, daemon=True); t.start()
    server = ThreadedHTTPServer(("0.0.0.0", PORT), Handler)
    try: server.serve_forever()
    except KeyboardInterrupt: pass
    finally:
        proc.terminate()
        try: proc.wait(timeout=2)
        except subprocess.TimeoutExpired: proc.kill()
PY
  chmod +x /usr/local/bin/picam_mjpeg_server.py

  cat >/etc/systemd/system/picam-camera.service <<EOF
[Unit]
Description=PiCam MJPEG Stream (:8080) via rpicam-vid
After=network.target wlan0-ap-static.service
Requires=wlan0-ap-static.service

[Service]
Environment=PICAM_WIDTH=${WIDTH}
Environment=PICAM_HEIGHT=${HEIGHT}
Environment=PICAM_FPS=${FPS}
Environment=PICAM_PORT=8080
Environment=PICAM_ORIENTATION=normal
ExecStart=/usr/bin/python3 /usr/local/bin/picam_mjpeg_server.py
Restart=always
RestartSec=1
WorkingDirectory=/root

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable --now picam-camera
}

main() {
  require_root
  pkg_install
  unmanage_wlan0
  static_ip_oneshot
  configure_dnsmasq
  configure_hostapd
  rfkill unblock wifi || true
  deploy_web
  deploy_sensors
  deploy_camera

  echo "==> Final info:"
  echo "AP SSID: ${SSID}  Password: ${PASSPHRASE}"
  echo "Open:    http://${AP_IP}"
  echo "Stream:  http://${AP_IP}:8080/stream.mjpg"
  echo "Rebooting in 3 seconds..."
  sleep 3
  reboot
}

main
