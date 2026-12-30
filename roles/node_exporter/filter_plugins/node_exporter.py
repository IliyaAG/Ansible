"""Filters used by the node_exporter role."""

from ansible.errors import AnsibleFilterError

# The flags of these collectors do not follow --collector.<name>.<option>
OPTION_PREFIX = {"powersupplyclass": "powersupply"}
TRUE = ("true", "yes", "on", "1")
FALSE = ("false", "no", "off", "0")


def _as_bool(name, value):
    if isinstance(value, bool):
        return value
    if str(value).lower() in TRUE:
        return True
    if str(value).lower() in FALSE:
        return False
    raise AnsibleFilterError(
        "node_exporter_collectors.%s must be true, false or a dict of options, not %r" % (name, value)
    )


def _split(name, value):
    """Return (enabled, options) for one entry of node_exporter_collectors."""
    if value is None:
        return True, {}
    if hasattr(value, "items"):
        options = dict(value)
        return _as_bool(name, options.pop("enabled", True)), options
    return _as_bool(name, value), {}


def enabled_collectors(collectors):
    return sorted(name for name, value in collectors.items() if _split(name, value)[0])


def collector_args(collectors):
    """{systemd: {unit-include: x}, wifi: false} -> command line flags."""
    args = []
    for name in sorted(collectors):
        enabled, options = _split(name, collectors[name])
        args.append("--%scollector.%s" % ("" if enabled else "no-", name))
        if not enabled:
            continue
        for option in sorted(options):
            value = options[option]
            flag = "collector.%s.%s" % (OPTION_PREFIX.get(name, name), option)
            if value is None:
                continue
            if isinstance(value, bool):
                args.append("--%s%s" % ("" if value else "no-", flag))
            elif isinstance(value, (list, tuple)):
                args.extend("--%s=%s" % (flag, item) for item in value)
            else:
                args.append("--%s=%s" % (flag, value))
    return args


def unknown_flags(args, help_text):
    """Flags in args that the given "node_exporter --help" output does not list."""
    known = set()
    for word in help_text.replace("[no-]", "").split():
        if word.startswith("--"):
            known.add(word[2:].split("=")[0])
    unknown = []
    for arg in args:
        flag = arg.split("=")[0]
        if not flag.startswith("--"):
            continue
        name = flag[2:]
        if name not in known and not (name.startswith("no-") and name[3:] in known):
            unknown.append(flag)
    return unknown


def endpoints(addresses):
    """Listen addresses -> [{host, port, connect}]; vsock and other schemes are skipped."""
    result = []
    for address in addresses:
        if "://" in address:
            continue
        host, sep, port = address.rpartition(":")
        if not sep or not port.isdigit():
            raise AnsibleFilterError("Listen address %r must look like host:port or :port" % address)
        connect = {"": "127.0.0.1", "0.0.0.0": "127.0.0.1", "[::]": "[::1]"}.get(host, host)
        result.append({"host": host, "port": int(port), "connect": connect})
    return result


def firewall_rules(ports, sources, absent, remove=False):
    """One entry per rule: {port, source, state}; source "" means everyone."""
    wanted = [] if remove else (list(sources) or [""])
    unwanted = [""] + list(sources) + list(absent) if remove else list(absent) + ([""] if sources else [])
    return [
        {"port": port, "source": source, "state": state}
        for port in ports
        for state, group in (("present", wanted), ("absent", unwanted))
        for source in dict.fromkeys(group)
        if state == "present" or source not in wanted
    ]


def socket_stream(address):
    """Listen address -> ListenStream= value."""
    if address.startswith("vsock://"):
        return "vsock:" + address[len("vsock://"):]
    host, _sep, port = address.rpartition(":")
    return "%s:%s" % (host, port) if host else port


def systemd_quote(value):
    """Quote one ExecStart=/Environment= word: no specifier or variable expansion."""
    text = str(value).replace("\\", "\\\\").replace('"', '\\"').replace("%", "%%")
    return '"%s"' % text


def systemd_exec_quote(value):
    return systemd_quote(value).replace("$", "$$")


def repeat(values, option):
    """[a, b] or {k: v} -> [option, a, option, b] / [option, k=v]."""
    if hasattr(values, "items"):
        values = ["%s=%s" % (key, values[key]) for key in sorted(values)]
    result = []
    for value in values:
        result += [option, str(value)]
    return result


def drop_empty(data):
    """Drop keys whose value is null, "", [] or {}; false and 0 stay."""
    return {
        key: value
        for key, value in data.items()
        if value is not None and not (hasattr(value, "__len__") and len(value) == 0)
    }


class FilterModule:
    def filters(self):
        return {
            "node_exporter_collector_args": collector_args,
            "node_exporter_drop_empty": drop_empty,
            "node_exporter_enabled_collectors": enabled_collectors,
            "node_exporter_endpoints": endpoints,
            "node_exporter_firewall_rules": firewall_rules,
            "node_exporter_repeat": repeat,
            "node_exporter_socket_stream": socket_stream,
            "node_exporter_systemd_exec_quote": systemd_exec_quote,
            "node_exporter_systemd_quote": systemd_quote,
            "node_exporter_unknown_flags": unknown_flags,
        }
