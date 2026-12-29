import json
import random
import urllib.request

import tenda_tune

# Módulos ocultos que suelen existir en routers Tenda (V03.03.01.40).
# Los sondeamos para ver si alguno está frenando la red.
SONDEOS = [
    ("goform/getQos", "qosCfg,qosAdvCfg,qosLimit,qosRule,qosP2P,qosDownload"),
    ("goform/getLimit", "limitCfg,limitRate,rateLimit"),
    ("goform/getParentControl", "parentalControl,parentCtrl"),
    ("goform/getWifiQos", "wifiQos,wifiRateLimit"),
    ("goform/getAdvanced", "advancedCfg,txPower,wirelessPower,wifiPower,txPowerCfg"),
    ("goform/getSysStatus", "sysStatus,wifiStatus,dhcpStatus"),
    ("goform/getDhcp", "dhcpCfg,dhcpLimit,dhcpClient,dhcpAdvCfg"),
    ("goform/getFirewall", "firewallCfg,spiderFilter,ipFilter,firewall"),
    ("goform/getPortForward", "portForward,upnp,upnpAdv"),
    ("goform/getBandwidth", "bandwidthCfg,trafficLimit,bandwidthLimit"),
    ("goform/getTime", "timeCfg,sntp,timeZone"),
    ("goform/getDiag", "diagCfg,pingCfg,tracerouteCfg"),
    ("goform/getRemote", "remoteCfg,remoteAccess"),
    ("goform/getFirmware", "fwInfo,firmwareInfo,version"),
]


def sonda() -> None:
    op = tenda_tune.login()
    print("= SONDEANDO MODULOS OCULTOS DEL ROUTER =\n")
    found = {}
    for goform, mods in SONDEOS:
        url = f"{tenda_tune.BASE}/{goform}?modules={mods}&random={random.random():.6f}"
        req = urllib.request.Request(url, headers={"Referer": tenda_tune.BASE + "/"})
        try:
            raw = op.open(req, timeout=8).read().decode("utf-8", "replace")
        except Exception as e:
            print(f"err        {goform} ({type(e).__name__})")
            continue
        try:
            d = json.loads(raw)
        except json.JSONDecodeError:
            print(f"raw/nojson {goform}  ({len(raw)} bytes) {raw[:60]!r}")
            continue
        keys = [k for k in d if not k.startswith("_")]
        if keys:
            print(f"ENCONTRADO {goform}: {keys}")
            found[goform] = d
        else:
            print(f"vacío      {goform}")
    print()
    if found:
        print("= HALLAZGOS (config que puede frenar la red) =")
        print(json.dumps(found, indent=2, ensure_ascii=False))
    else:
        print("SIN MODULOS OCULTOS accesibles vía GET.")
        print("El firmware ya expuso toda su config en getWifi / getSysTools / getWAN.")
        print("=> No hay QoS, limite de velocidad ni control parental que lo este frenando.")


if __name__ == "__main__":
    sonda()
