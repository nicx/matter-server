#!/usr/bin/env python3
"""Record which border router publishes the Thread mesh prefix, and when that changes.

Reads the serial log of a listen-only ESP32-C6 (ESPHome, lines tagged "netdata":
role, partition, leader and every on-mesh prefix / route with the publishing
router's RLOC16), timestamps it, and on every change names the publishers:
RLOC16 -> extended address (live route table of a mains-powered Matter router)
-> border router name (its _meshcop._udp "xa" record).

Run with a Python that has pyserial, aiohttp and zeroconf (ESPHome's venv does):
  ~/Library/ESPHome/venv/bin/python Scripts/thread-netdata-logger.py /dev/cu.usbmodemXXXX
Log: ~/Library/Logs/MatterServer/thread-netdata.log
"""
import asyncio, os, re, sys, time

import aiohttp
import serial
from zeroconf import ServiceBrowser, Zeroconf

LOG = os.path.expanduser('~/Library/Logs/MatterServer/thread-netdata.log')
WS = os.environ.get('MATTER_WS', 'http://127.0.0.1:5580/ws')


def write(text):
    line = '%s %s' % (time.strftime('%F %T'), text)
    print(line, flush=True)
    with open(LOG, 'a') as f:
        f.write(line + '\n')


def border_routers(seconds=5):
    """extended address -> instance name of every advertised border router"""
    found = {}

    class Listener:
        def add_service(self, zc, kind, name):
            info = zc.get_service_info(kind, name, timeout=3000)
            if info and info.properties.get(b'xa'):
                found[int.from_bytes(info.properties[b'xa'], 'big')] = name.split('._meshcop')[0]

        update_service = add_service

        def remove_service(self, *_):
            pass

    zc = Zeroconf()
    try:
        ServiceBrowser(zc, '_meshcop._udp.local.', Listener())
        time.sleep(seconds)
    finally:
        zc.close()
    return found


async def route_table():
    """router RLOC16 -> extended address, read live from the first router that answers"""
    async with aiohttp.ClientSession() as session, session.ws_connect(WS, max_msg_size=0) as ws:

        async def call(command, args=None):
            await ws.send_json({'message_id': command, 'command': command, 'args': args or {}})
            while True:
                msg = await ws.receive_json(timeout=20)
                if msg.get('message_id') == command:
                    return msg.get('result')

        for node in await call('get_nodes'):
            if node['available'] and node['attributes'].get('0/53/1') in (5, 6):
                result = await call('read_attribute', {'node_id': node['node_id'], 'attribute_path': '0/53/8'})
                if result:
                    table = list(result.values())[0]
                    return {e['1']: e['0'] for e in table}
    return {}


def publishers(state):
    rlocs = sorted({int(x, 16) for x in re.findall(r'@0x([0-9a-f]{4})', state)})
    try:
        routers, names = asyncio.run(route_table()), border_routers()
    except Exception as err:  # the raw line is already logged; names are a bonus
        return 'publisher lookup failed: %s' % type(err).__name__
    out = []
    for r in rlocs:
        ext = routers.get(r & 0xfc00)
        out.append('0x%04x=%s' % (r, names.get(ext, 'ext %016x' % ext if ext else 'unknown')))
    return 'publishers: ' + ', '.join(out)


def main():
    if len(sys.argv) != 2:
        sys.exit('usage: thread-netdata-logger.py <serial port>')
    os.makedirs(os.path.dirname(LOG), exist_ok=True)
    write('logger started on %s' % sys.argv[1])
    while True:
        try:
            port = serial.Serial()
            port.port, port.baudrate, port.timeout = sys.argv[1], 115200, 1
            port.dtr = port.rts = False  # opening must not reset the board
            port.open()
            while True:
                line = port.readline().decode(errors='ignore')
                line = re.sub(r'\x1b\[[0-9;]*m', '', line).strip()
                if line.startswith('ESP-ROM') or line.startswith('[E]'):
                    write('device: ' + line)
                m = re.search(r'\[netdata[^\]]*\]: (.*)', line)
                if m:
                    write(m.group(1))
                    if m.group(1).startswith('CHANGE') and '@0x' in m.group(1):
                        write(publishers(m.group(1)))
        except (serial.SerialException, OSError) as err:
            write('serial port lost (%s), retrying' % type(err).__name__)
            time.sleep(10)


if __name__ == '__main__':
    main()
