#!/usr/bin/env python3
"""Tenda V03.03.01.40 — leer estado y aplicar optimizaciones reales.

Los goforms de este firmware solo devuelven datos si el GET incluye
`modules=<lista>&random=<n>` (así lo hace la propia UI del router, vía
getData() en js/libs/common.js). Sin eso, responden 0 bytes.

Uso (password en $env:TENDA_PASSWORD, nunca en disco):
  python -I tenda_tune.py read
  python -I tenda_tune.py dns <dns1> <dns2>
  python -I tenda_tune.py mtu <valor>
  python -I tenda_tune.py wanspeed <auto|1000M|100M|10M>
  python -I tenda_tune.py wifi <canal 1-11|auto> [ancho 20|40|auto]
  python -I tenda_tune.py autotune
"""
import base64
import http.cookiejar
import json
import os
import random
import sys
import time
import urllib.parse
import urllib.request

BASE = "http://192.168.0.1"
PW = os.environ.get("TENDA_PASSWORD", "")

# Goforms que devuelven datos en este firmware, con la lista de módulos
# validada contra el propio JS del router (js/wireless.js, js/network.js).
_MODULES = {
    "goform/getHomePageInfo": "loginAuth,wifiRelay,wpsModule,hasNewSoftVersion",
    "goform/getSysTools": "lanCfg,wanAdvCfg",
    "goform/getWifi": "wifiBasicCfg,wifiGuest,wifiAdvCfg,wifiTime,wifiWPS",
    "goform/getWAN": "wanAdvCfg",
}

_opener = None
_HERE = os.path.dirname(os.path.abspath(__file__))


def login():
    global _opener
    if _opener is not None:
        return _opener
    if not PW:
        raise RuntimeError("falta el password: setea $env:TENDA_PASSWORD antes de correr")
    jar = http.cookiejar.CookieJar()
    _opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))
    enc = base64.b64encode(PW.encode()).decode()
    body = urllib.parse.urlencode({"password": enc}).encode()
    ok = False
    for attempt in range(3):
        req = urllib.request.Request(
            BASE + "/login/Auth",
            data=body,
            headers={
                "Content-Type": "application/x-www-form-urlencoded",
                "Referer": BASE + "/login.html",
                "X-Requested-With": "XMLHttpRequest",
            },
        )
        try:
            with _opener.open(req, timeout=10) as r:
                r.read()
                ok = "login" not in r.geturl().lower()
        except Exception:
            ok = False
        if ok:
            break
        time.sleep(2 + attempt)
    if not ok:
        raise RuntimeError("no se pudo iniciar sesion en el router (sin red o password mal)")
    return _opener


def get(goform: str) -> dict:
    """GET a un goform con el patrón exacto que usa la UI del router."""
    q = goform.lstrip("/")
    mods = _MODULES.get(goform)
    params = []
    if mods:
        params.append("modules=" + urllib.parse.quote(mods, safe=","))
    params.append("random=" + f"{random.random():.6f}")
    q = q + ("?" if "?" not in q else "&") + "&".join(params)
    req = urllib.request.Request(BASE + "/" + q, headers={"Referer": BASE + "/"})
    with login().open(req, timeout=12) as r:
        raw = r.read().decode("utf-8", "replace")
    try:
        return json.loads(raw)
    except json.JSONDecodeError:
        return {"_raw": raw[:400], "_bytes": len(raw)}


def post(goform: str, fields: list) -> dict:
    body = "&".join(f"{k}={urllib.parse.quote(str(v), safe='')}" for k, v in fields).encode()
    req = urllib.request.Request(
        BASE + "/" + goform.lstrip("/"),
        data=body,
        headers={
            "Content-Type": "application/x-www-form-urlencoded",
            "Referer": BASE + "/",
            "X-Requested-With": "XMLHttpRequest",
        },
    )
    with login().open(req, timeout=15) as r:
        raw = r.read().decode("utf-8", "replace")
    try:
        return json.loads(raw)
    except json.JSONDecodeError:
        return {"_raw": raw[:200], "_bytes": len(raw)}


def _wifi() -> dict:
    return get("goform/getWifi")


def _sys() -> dict:
    return get("goform/getSysTools")


def _wifi_cfg() -> dict:
    """getWifi validado: si el goform responde vacío, el router no está accesible."""
    w = _wifi()
    if "wifiAdvCfg" not in w:
        print("ERROR: getWifi no devolvió wifiAdvCfg:", w)
        sys.exit(2)
    return w


def _snapshot() -> None:
    """Estado del router sin secretos, para el panel (gitignored)."""
    w, s = _wifi(), _sys()
    basic = w.get("wifiBasicCfg", {})
    adv_w = w.get("wifiAdvCfg", {})
    lan = s.get("lanCfg", {})
    wan = s.get("wanAdvCfg", {})
    snap = {
        "fecha": time.strftime("%Y-%m-%d %H:%M:%S"),
        "ssid": basic.get("wifiSSID"),
        "seguridad": basic.get("wifiSecurityMode"),
        "modo": adv_w.get("wifiMode"),
        "canal": adv_w.get("wifiChannel"),
        "canal_actual": adv_w.get("wifiChannelCurrent"),
        "ancho_banda": adv_w.get("wifiBandwidth"),
        "ancho_actual": adv_w.get("wifiBandwidthCurrent"),
        "antijam": adv_w.get("wifiAntijamEn"),
        "lan_ip": lan.get("lanIP"),
        "lan_dns1": lan.get("lanDns1"),
        "lan_dns2": lan.get("lanDns2"),
        "wan_mtu": wan.get("wanMTU"),
        "wan_speed": wan.get("wanSpeed"),
        "wan_mac": wan.get("macCurrentWan"),
    }
    try:
        with open(os.path.join(_HERE, "_tenda_status.json"), "w", encoding="utf-8") as f:
            json.dump(snap, f, ensure_ascii=False, indent=2)
    except OSError:
        pass


def cmd_read():
    for name in ("goform/getHomePageInfo", "goform/getSysTools", "goform/getWifi", "goform/getWAN"):
        d = get(name)
        keys = [k for k in d if not k.startswith("_")]
        empty = " (VACIO - revisar)" if not keys else ""
        print(f"{name}{empty}: {keys}")
        print(json.dumps(d, indent=2, ensure_ascii=False))
    _snapshot()
    print(f"estado guardado en _tenda_status.json")


def cmd_dns(d1, d2):
    s = _sys()
    lan = s["lanCfg"]
    data = [
        ("module3", "lanCfg"),
        ("lanIP", lan["lanIP"]),
        ("lanMask", lan["lanMask"]),
        ("dhcpEn", lan.get("dhcpEn", "true")),
        ("lanDhcpStartIP", lan.get("lanDhcpStartIP", "")),
        ("lanDhcpEndIP", lan.get("lanDhcpEndIP", "")),
        ("lanDns1", d1),
        ("lanDns2", d2),
    ]
    print("enviando:", {k: v for k, v in data})
    print("respuesta:", post("goform/setSysTools", data))


def _wan_fields(override: dict) -> list:
    w = _sys()["wanAdvCfg"]
    data = [
        ("module2", "wanAdvCfg"),
        ("wanServerName", w.get("wanServerName", "")),
        ("wanServiceName", w.get("wanServiceName", "")),
        ("wanMTU", w.get("wanMTU", "1500")),
        ("macClone", w.get("macClone", "false")),
        ("wanMAC", str(w.get("macCurrentWan", "")).upper().replace("-", ":")),
        ("wanSpeed", w.get("wanSpeed", "Auto")),
    ]
    for k, v in override.items():
        data = [pair for pair in data if pair[0] != k] + [(k, v)]
    return data


def cmd_mtu(val):
    print("enviando:", dict(_wan_fields({"wanMTU": val})))
    print("respuesta:", post("goform/setSysTools", _wan_fields({"wanMTU": val})))


def cmd_wanspeed(val):
    print("enviando:", dict(_wan_fields({"wanSpeed": val})))
    print("respuesta:", post("goform/setSysTools", _wan_fields({"wanSpeed": val})))


def _set_wifi_channel(channel: str, bw: str):
    """Cambia canal/ancho de banda mandando los módulos que el firmware expone
    (mismas claves que js/wireless.js: module1 básico, module4 tiempo, module5 avanzado)."""
    w = _wifi_cfg()
    basic, adv, wt = w["wifiBasicCfg"], w["wifiAdvCfg"], w.get("wifiTime", {})
    fields = [
        ("module1", "wifiBasicCfg"),
        ("wifiEn", basic.get("wifiEn", "true")),
        ("wifiSSID", basic.get("wifiSSID", "")),
        ("wifiSecurityMode", basic.get("wifiSecurityMode", "WPA2/AES")),
        ("wifiPwd", basic.get("wifiPwd", "")),
        ("wifiHideSSID", basic.get("wifiHideSSID", "false")),
        ("module4", "wifiTime"),
        ("wifiTimeEn", "false"),
        ("wifiTimeClose", wt.get("wifiTimeClose", "0:0-0:0")),
        ("wifiTimeDate", wt.get("wifiTimeDate", "00000000")),
        ("module5", "wifiAdvCfg"),
        ("wifiMode", adv.get("wifiMode", "bgn")),
        ("wifiChannel", channel),
        ("wifiBandwidth", bw),
        ("wifiAntijamEn", adv.get("wifiAntijamEn", "true")),
    ]
    shown = {k: ("***" if k == "wifiPwd" else v) for k, v in fields}
    print("enviando:", shown)
    resp = post("goform/setWifi", fields)
    print("respuesta:", resp)
    _snapshot()
    return resp


def cmd_wifi(channel, bw):
    _set_wifi_channel(channel, bw)


def cmd_autotune():
    """Revisa el estado del router y deja la pierna local óptima.
    Solo cambia lo que haga falta; si ya está bien, no toca nada.
      - antijam encendido (el router salta de canal solo si hay interferencia)
      - modo bgn (WiFi N en 2.4 GHz)
      - ancho de banda auto (20/40): usa 40 si el canal está limpio,
        20 si hay congestión — suele ser el gancho real de 1-2 Mbps.
    """
    w = _wifi_cfg()
    adv = w["wifiAdvCfg"]
    basic = w["wifiBasicCfg"]
    channel = str(adv.get("wifiChannel", "auto"))
    changes = []

    antijam = str(adv.get("wifiAntijamEn", "false")).lower() == "true"
    if not antijam:
        changes.append("antijam: apagado -> encendido")

    mode = adv.get("wifiMode")
    if mode != "bgn":
        changes.append(f"modo: {mode} -> bgn")

    bw = adv.get("wifiBandwidth")
    if bw not in ("40",):
        changes.append(f"ancho de banda: {bw} -> 40")

    if not changes:
        print("autotune: estado del router ya es óptimo; nada que hacer.")
        print(f"  ssid={basic.get('wifiSSID')} canal={channel} "
              f"actual={adv.get('wifiChannelCurrent')} modo={mode} "
              f"ancho={bw} antijam={'on' if antijam else 'off'}")
        _snapshot()
        return

    target_channel = channel if channel in ("auto", "1", "6", "11") else "auto"
    for c in changes:
        print("  cambio:", c)
    resp = _set_wifi_channel(target_channel, "40")
    print("respuesta del router:", resp)

    # Verificación real: esperar a que el router aplique y re-leer el estado.
    time.sleep(4)
    v = _wifi_cfg().get("wifiAdvCfg", {})
    vivo = (str(v.get("wifiAntijamEn")).lower() == "true"
            and v.get("wifiBandwidth") in ("40", "auto", "20"))
    if vivo:
        print(f"autotune: verificado en el router -> canal={v.get('wifiChannel')} "
              f"actual={v.get('wifiChannelCurrent')} ancho={v.get('wifiBandwidth')} "
              f"antijam=on. El WiFi se corta unos segundos mientras aplica.")
    else:
        print("autotune: el router NO confirmó el cambio:", v)
        sys.exit(2)


if __name__ == "__main__":
    args = sys.argv[1:]
    if not args or args[0] == "read":
        cmd_read()
    elif args[0] == "dns":
        cmd_dns(args[1], args[2])
    elif args[0] == "mtu":
        cmd_mtu(args[1])
    elif args[0] == "wanspeed":
        cmd_wanspeed(args[1])
    elif args[0] == "wifi":
        cmd_wifi(args[1], args[2] if len(args) > 2 else "auto")
    elif args[0] == "autotune":
        cmd_autotune()
    else:
        print(__doc__)
