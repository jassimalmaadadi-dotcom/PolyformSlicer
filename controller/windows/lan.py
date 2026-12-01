"""DNS-SD advertisements for pairing and the installed local controller."""
from contextlib import contextmanager
import socket

import ifaddr
from zeroconf import IPVersion, ServiceInfo, Zeroconf, NonUniqueNameException, NotRunningException

from .pairing import SERVICE, private_ip

CONTROLLER_SERVICE = "_studio-companion._tcp.local."


def addresses():
    return sorted(set(ip.ip for adapter in ifaddr.get_adapters() for ip in adapter.ips
                      if isinstance(ip.ip, str) and private_ip(ip.ip)))


@contextmanager
def advertise(hostname, port, kind, label, properties):
    ips = addresses()
    if not ips:
        raise OSError("local_network_unavailable")
    service = ServiceInfo(
        kind, label + "." + kind, addresses=[socket.inet_aton(ip) for ip in ips],
        port=port, properties=properties, server=hostname + "."
    )
    dns = Zeroconf(interfaces=ips, ip_version=IPVersion.V4Only)
    registered = False
    try:
        try:
            dns.register_service(service)
        except (NonUniqueNameException, NotRunningException) as error:
            raise OSError("local_network_unavailable") from error
        registered = True

        def withdraw():
            nonlocal registered
            if registered:
                registered = False
                dns.unregister_service(service)

        yield withdraw
    finally:
        try:
            if registered:
                dns.unregister_service(service)
        finally:
            dns.close()


def invitation_advertisement(hostname):
    def registration(port, properties):
        return advertise(hostname, port, SERVICE, properties["id"], properties)
    return registration
