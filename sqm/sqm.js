'use strict';
'require fs';
'require ui';
'require rpc';
'require uci';
'require view';
'require form';
'require tools.widgets as widgets';

return view.extend({

    handleGetHelpText: function(scriptName, tbl) {
        return fs.read('/usr/lib/sqm/' + scriptName + '.help').then(function(text) {
            if (text) return [scriptName, text];
        });
    },

    handleEnableSQM: rpc.declare({
        object: 'luci',
        method: 'setInitAction',
        params: ['sqm', 'enable'],
        expect: { result: false }
    }),

    load: function() {
        return Promise.all([
            L.resolveDefault(fs.list('/var/run/sqm/available_qdiscs'), []),
            L.resolveDefault(
                fs.list('/usr/lib/sqm').then(L.bind(function(scripts) {
                    var tasks = [];
                    for (var i = 0; i < scripts.length; i++) {
                        if (scripts[i].name.search(/\.qos$/) !== -1) {
                            tasks.push(L.resolveDefault(
                                this.handleGetHelpText(scripts[i].name, {}),
                                [scripts[i].name, null]
                            ));
                        }
                    }
                    return Promise.all(tasks);
                }, this)),
                []
            ),
            uci.load('sqm'),
            L.resolveDefault(fs.read('/usr/lib/sqm/Seg_Layer_Cake.version'), null)
        ]);
    },

    render: function(data) {
        var qdiscs  = data[0];
        var scripts = data[1];
        var slcVersion = data[3] ? String(data[3]).trim() : null;

        if (qdiscs.length === 0) {
            ui.addNotification(null, E('div', { class: 'left' }, [
                E('p', _('The SQM service seems to be disabled. Please use the button below to activate this service.')),
                E('button', {
                    class: 'btn cbi-button-active',
                    click: ui.createHandlerFn(this, function() {
                        return fs.exec('/etc/init.d/sqm', ['enable'])
                            .then(function() { return fs.exec('/etc/init.d/sqm', ['start']); })
                            .then(function() { location.reload(); });
                    })
                }, _('Enable SQM'))
            ]));
        }

        var m, s, o;
        m = new form.Map('sqm', _('Smart Queue Management'));
        m.description = _('With <abbr title="Smart Queue Management">SQM</abbr> you ' +
            'can enable traffic shaping, better mixing (Fair Queueing), ' +
            'active queue length management (AQM) ' +
            'and prioritisation on one network interface.');

        s = m.section(form.TypedSection, 'queue', _('Queues'));
        s.anonymous  = true;
        s.addremove  = true;

        s.tab('tab_basic',     _('Basic Settings'));
        s.tab('tab_qdisc',     _('Queue Discipline'));
        s.tab('tab_linklayer', _('Link Layer Adaptation'));
        s.tab('tab_dscp',      _('DSCP Policies'));

        // ==================================================================
        // Helper: validate port lists (comma-separated ports and ranges)
        // ==================================================================
        // Accepted: "443", "80,443", "3000-4000", "80,443,3000-4000"
        // Rejected: spaces, non-digit chars, ports out of range, inverted ranges
        var validatePortList = function(section_id, value) {
            // Empty allowed (all port fields use rmempty:true)
            if (value == null || value === '')
                return true;

            // No whitespace anywhere
            if (/\s/.test(value))
                return _('Spaces are not allowed. Use commas without spaces (e.g. "80,443,3000-4000").');

            // Only digits, commas and dashes
            if (!/^[0-9,\-]+$/.test(value))
                return _('Only digits, commas and dashes are allowed (e.g. "80,443,3000-4000").');

            // Per-element validation: each must be a valid port or range
            var parts = value.split(',');
            for (var i = 0; i < parts.length; i++) {
                var p = parts[i];
                if (p === '')
                    return _('Empty element in the list (double comma or trailing comma?).');

                if (p.indexOf('-') !== -1) {
                    // Range "start-end"
                    var range = p.split('-');
                    if (range.length !== 2 || range[0] === '' || range[1] === '')
                        return _('Invalid range: "%s". Use "start-end" (e.g. "3000-4000").').format(p);

                    var start = parseInt(range[0], 10);
                    var end   = parseInt(range[1], 10);

                    if (isNaN(start) || isNaN(end))
                        return _('Invalid range: "%s".').format(p);
                    if (start < 1 || start > 65535 || end < 1 || end > 65535)
                        return _('Port out of range (1-65535) in "%s".').format(p);
                    if (start >= end)
                        return _('Range "%s": start must be less than end.').format(p);
                } else {
                    // Single port
                    var port = parseInt(p, 10);
                    if (isNaN(port) || port < 1 || port > 65535)
                        return _('Invalid port "%s" (must be 1-65535).').format(p);
                }
            }
            return true;
        };

        // ==================================================================
        // Helper: validate comma-separated IPv4 list (with optional CIDR)
        // ==================================================================
        // Accepted: "192.168.1.100", "192.168.1.100,10.0.0.5", "192.168.1.0/24"
        // Rejected: spaces, IPv6 syntax, malformed octets, mask out of range
        var validateIPv4List = function(section_id, value) {
            if (value == null || value === '')
                return true;

            if (/\s/.test(value))
                return _('Spaces are not allowed. Use commas without spaces (e.g. "192.168.1.100,192.168.1.101").');

            var parts = value.split(',');
            for (var i = 0; i < parts.length; i++) {
                var p = parts[i];
                if (p === '')
                    return _('Empty element in the list (double comma or trailing comma?).');

                // Optional CIDR /mask
                var addr = p;
                if (p.indexOf('/') !== -1) {
                    var sp = p.split('/');
                    if (sp.length !== 2 || sp[0] === '' || sp[1] === '')
                        return _('Invalid CIDR notation: "%s".').format(p);
                    addr = sp[0];
                    var mask = parseInt(sp[1], 10);
                    if (isNaN(mask) || String(mask) !== sp[1] || mask < 0 || mask > 32)
                        return _('Invalid IPv4 CIDR mask in "%s" (must be 0-32).').format(p);
                }

                // Dotted-quad: exactly 4 octets, each 0-255
                var oct = addr.split('.');
                if (oct.length !== 4)
                    return _('Invalid IPv4 address: "%s".').format(p);
                for (var j = 0; j < 4; j++) {
                    if (!/^[0-9]{1,3}$/.test(oct[j]))
                        return _('Invalid IPv4 octet in "%s".').format(p);
                    var v = parseInt(oct[j], 10);
                    if (v < 0 || v > 255)
                        return _('IPv4 octet out of range (0-255) in "%s".').format(p);
                }
            }
            return true;
        };

        // ==================================================================
        // Helper: validate comma-separated IPv6 list (with optional prefix)
        // ==================================================================
        // Accepted: "fd00::1", "fd00::1,fd00::2", "fd00::/64", "::1", "2001:db8::"
        // Rejected: spaces, IPv4 syntax, triple colon, multiple "::", mask out of range,
        //           stray leading/trailing ":" without "::"
        // Note: pragmatic validator — catches typos, not a full RFC4291 parser.
        //       IPv4-embedded IPv6 (::ffff:1.2.3.4) and zone IDs (%eth0) are not supported.
        var validateIPv6List = function(section_id, value) {
            if (value == null || value === '')
                return true;

            if (/\s/.test(value))
                return _('Spaces are not allowed. Use commas without spaces (e.g. "fd00::100,fd00::101").');

            var parts = value.split(',');
            for (var i = 0; i < parts.length; i++) {
                var p = parts[i];
                if (p === '')
                    return _('Empty element in the list (double comma or trailing comma?).');

                // Optional /prefix
                var addr = p;
                if (p.indexOf('/') !== -1) {
                    var sp = p.split('/');
                    if (sp.length !== 2 || sp[0] === '' || sp[1] === '')
                        return _('Invalid IPv6 prefix notation: "%s".').format(p);
                    addr = sp[0];
                    var mask = parseInt(sp[1], 10);
                    if (isNaN(mask) || String(mask) !== sp[1] || mask < 0 || mask > 128)
                        return _('Invalid IPv6 prefix length in "%s" (must be 0-128).').format(p);
                }

                // IPv6 must contain at least one ':'
                if (addr.indexOf(':') === -1)
                    return _('Not an IPv6 address: "%s".').format(p);

                // Triple colon never valid
                if (addr.indexOf(':::') !== -1)
                    return _('Invalid IPv6 (triple colon): "%s".').format(p);

                // At most one "::" (zero compression)
                var doubleColons = addr.split('::').length - 1;
                if (doubleColons > 1)
                    return _('Invalid IPv6 (multiple "::" not allowed): "%s".').format(p);

                // Block count check using non-empty blocks
                var blocks = addr.split(':');

                // Reject stray leading/trailing colon when "::" is absent
                if (doubleColons === 0 && (blocks[0] === '' || blocks[blocks.length - 1] === ''))
                    return _('Invalid IPv6 (stray leading or trailing colon): "%s".').format(p);

                var nonEmpty = 0;
                for (var j = 0; j < blocks.length; j++) {
                    if (blocks[j] !== '') nonEmpty++;
                }
                if (doubleColons === 1 && nonEmpty >= 8)
                    return _('Invalid IPv6 (compression "::" replaces nothing): "%s".').format(p);
                if (doubleColons === 0 && nonEmpty !== 8)
                    return _('Invalid IPv6 (must have 8 blocks or use "::"): "%s".').format(p);

                // Each non-empty block: 1-4 hex chars
                for (var k = 0; k < blocks.length; k++) {
                    var b = blocks[k];
                    if (b === '') continue;
                    if (!/^[0-9a-fA-F]{1,4}$/.test(b))
                        return _('Invalid IPv6 block "%s" in "%s".').format(b, p);
                }
            }
            return true;
        };

        // ==================================================================
        // Tab: DSCP Policies
        // ==================================================================
        // CAKE diffserv4 tier mapping reference (kernel sch_cake.c):
        //   Voice tier (highest): CS4, CS5, CS6, CS7, EF, VA
        //   Video tier:           CS2, CS3, AF2x, AF3x, AF4x
        //   Best Effort tier:     CS0, AF1x
        //   Bulk tier (lowest):   CS1, LEPHB

        // --- Installed version (written by install.sh) ---
        if (slcVersion) {
            o = s.taboption('tab_dscp', form.DummyValue, '_slc_version', ' ');
            o.rawhtml = true;
            o.default = '<span style="color:#00CED1; font-weight:bold;">%s</span>'
                .format('Seg_Layer_Cake v' + slcVersion);
        }

        // --- Multi-queue ---
        o = s.taboption('tab_dscp', form.Flag, 'enable_mq',
            _('Enable Multi-Queue (cake_mq)'));
        o.default     = '0';
        o.rmempty     = false;
        o.description = _('Use cake_mq for multi-core hardware or NIC queue support. ' +
                          'Off by default: without system tuning (one queue per core, ' +
                          'RPS off on the WAN, irqbalance) it can perform worse than ' +
                          'plain cake. Same default as sqm-scripts since 1.7.2.');

        // --- ctinfo ---
        o = s.taboption('tab_dscp', form.Flag, 'ctinfo_enable',
            _('Enable DSCP restore via conntrack (ctinfo)'));
        o.default     = '1';
        o.rmempty     = false;
        o.description = _('Store DSCP into conntrack mark and restore it on ingress using ctinfo. ' +
                          'Required for download classification: keep it enabled in every topology, ' +
                          'including behind another NAT router. With ctinfo off, only upload traffic ' +
                          'is classified.');

        // --- Priority IPs ---
        o = s.taboption('tab_dscp', form.Value, 'priority_ip',
            _('Priority device IPv4 address(es)'));
        o.placeholder = '192.168.1.100,192.168.1.101';
        o.rmempty     = true;
        o.validate    = validateIPv4List;
        o.description = _('One or more IPv4 addresses or prefixes of latency-sensitive devices ' +
                          '(console, PC, VoIP phone, workstation...), separated by commas. ' +
                          'Rules 1 to 3 below apply to these devices only.');

        o = s.taboption('tab_dscp', form.Value, 'priority_ip6',
            _('Priority device IPv6 address(es) or prefix(es)'));
        o.placeholder = 'fd00::100,fd00::101';
        o.rmempty     = true;
        o.validate    = validateIPv6List;
        o.description = _('One or more IPv6 addresses or prefixes of latency-sensitive devices, ' +
                          'separated by commas. If these devices use IPv6, fill this in too: ' +
                          'rules 1 to 3 do not match their IPv6 traffic from the IPv4 address.');

        // ==== UDP ====
        o = s.taboption('tab_dscp', form.Flag, 'priority_udp_enable',
            _('Enable Priority UDP classification'));
        o.default     = '0';
        o.rmempty     = false;
        o.description = _('Rule 1 of 4. Marks UDP traffic from/to the priority devices above, ' +
                          'on the specified ports, with the selected DSCP value. ' +
                          'Suitable for VoIP, video calls and other real-time apps.');

        o = s.taboption('tab_dscp', form.ListValue, 'priority_udp_dscp',
            _('Priority DSCP — UDP'));
        o.value('ef',   _('EF — Expedited Forwarding (→ Voice tier, highest) ★ recommended'));
        o.value('va',   _('VA — Voice Admit (→ Voice tier)'));
        o.value('cs5',  _('CS5 — Signaling (→ Voice tier)'));
        o.value('cs4',  _('CS4 — Real-time interactive (→ Voice tier on diffserv4 only)'));
        o.value('af41', _('AF41 — Multimedia conferencing low drop (→ Video tier)'));
        o.value('af42', _('AF42 — Multimedia conferencing medium drop (→ Video tier)'));
        o.value('af43', _('AF43 — Multimedia conferencing high drop (→ Video tier)'));
        o.value('af31', _('AF31 — Multimedia streaming (→ Video tier)'));
        o.value('af32', _('AF32 — Multimedia streaming medium drop (→ Video tier)'));
        o.value('af33', _('AF33 — Multimedia streaming high drop (→ Video tier)'));
        o.value('cs3',  _('CS3 — Broadcast (→ Video tier)'));
        o.value('cs2',  _('CS2 — OAM (→ Video tier)'));
        o.value('cs0',  _('CS0 — Default (→ Best Effort tier)'));
        o.default     = 'ef';
        o.rmempty     = false;
        o.depends('priority_udp_enable', '1');
        o.description = _('DSCP value applied to matched UDP traffic. ' +
                          'EF is the safest choice: it reaches the Voice tier on diffserv3, ' +
                          'diffserv4 and diffserv8 alike, and Wi-Fi maps it to AC_VO. ' +
                          'CS4 only reaches the Voice tier on diffserv4 and diffserv8 — on ' +
                          'diffserv3, the sqm-scripts default, it falls into Best Effort.');

        o = s.taboption('tab_dscp', form.Value, 'priority_udp_ports',
            _('Priority UDP ports'));
        o.placeholder = '3659,3074,3478-3480,10000-45000';
        o.rmempty     = true;
        o.depends('priority_udp_enable', '1');
        o.validate    = validatePortList;
        o.description = _('Comma-separated ports or ranges used by latency-sensitive UDP applications. ' +
                          'Only these ports are prioritized. Examples to copy: ' +
                          '<br><b>Teams:</b> 3478-3481,50000-50059 ' +
                          '<br><b>Zoom:</b> 3478-3479,8801-8810 ' +
                          '<br><b>Webex:</b> 5004,9000 ' +
                          '<br><b>Google Meet:</b> 3478,19302-19309 ' +
                          '<br><b>FaceTime:</b> 3478-3497,16384-16387,16393-16402 ' +
                          '<br><b>Remote desktop (RDP):</b> 3389 ' +
                          '<br><b>VPN:</b> WireGuard 51820 • OpenVPN 1194 • IPsec/IKEv2 500,4500 ' +
                          '<br><b>VoIP phone:</b> 5060-5061 plus the RTP range given by your phone or provider ' +
                          '<br><b>Consoles:</b> 3074,3478-3480,3659, and often 10000-45000 ' +
                          '<br>A wide range also matches any other UDP traffic using a port inside it. ' +
                          'A VPN tunnel is a single flow for CAKE: everything inside it gets the ' +
                          'class you set here, downloads included.');

        // ==== TCP ====
        o = s.taboption('tab_dscp', form.Flag, 'priority_tcp_enable',
            _('Enable Priority TCP classification'));
        o.default     = '0';
        o.rmempty     = false;
        o.description = _('Rule 2 of 4. Marks TCP traffic from/to the priority devices above, ' +
                          'on the specified ports, with the selected DSCP value. The default value, ' +
                          'CS0, gives no priority: select AF41 to prioritize a remote desktop ' +
                          'or a video call.');

        o = s.taboption('tab_dscp', form.ListValue, 'priority_tcp_dscp',
            _('Priority DSCP — TCP'));
        o.value('ef',   _('EF — Expedited Forwarding (→ Voice tier)'));
        o.value('cs5',  _('CS5 — Signaling (→ Voice tier)'));
        o.value('cs4',  _('CS4 — Real-time interactive (→ Voice tier)'));
        o.value('af41', _('AF41 — Multimedia conferencing (→ Video tier)'));
        o.value('af42', _('AF42 — Multimedia conferencing medium drop (→ Video tier)'));
        o.value('af43', _('AF43 — Multimedia conferencing high drop (→ Video tier)'));
        o.value('af31', _('AF31 — Multimedia streaming (→ Video tier)'));
        o.value('cs3',  _('CS3 — Broadcast / Signaling (→ Video tier)'));
        o.value('cs2',  _('CS2 — OAM / network mgmt (→ Video tier)'));
        o.value('cs0',  _('CS0 — Default (→ Best Effort) ★ recommended for login/control TCP'));
        o.default     = 'cs0';
        o.rmempty     = false;
        o.depends('priority_tcp_enable', '1');
        o.description = _('DSCP value applied to matched TCP traffic. ' +
                          'CS0 is the default: login and control TCP shouldn\'t compete with ' +
                          'real-time UDP. Pick AF41 instead for remote desktop or video ' +
                          'conferencing, where the TCP flow is the latency-sensitive one.');

        o = s.taboption('tab_dscp', form.Value, 'priority_tcp_ports',
            _('Priority TCP ports'));
        o.placeholder = '3074,3659';
        o.rmempty     = true;
        o.depends('priority_tcp_enable', '1');
        o.validate    = validatePortList;
        o.description = _('Comma-separated TCP ports used by latency-sensitive applications. ' +
                          'Examples to copy: ' +
                          '<br><b>Remote desktop:</b> RDP 3389 • VNC 5900 ' +
                          '<br><b>SSH:</b> 22 ' +
                          '<br><b>Video calls when UDP is blocked:</b> Webex 5004 • Zoom 8801-8802 ' +
                          '<br><b>Console login and sessions:</b> 3074,3659 ' +
                          '<br>Bulk TCP (patch downloads, cloud sync) does not belong here — ' +
                          'see the Bulk rule below.');

        // ==== Size tiers (2.0.0) ====
        o = s.taboption('tab_dscp', form.Flag, 'priority_size_tiers',
            _('Size tiers on priority traffic'));
        o.default     = '0';
        o.rmempty     = false;
        o.description = _('Refines rules 1 and 2 by packet size. UDP: small packets keep the class above, ' +
                          'medium packets get the medium class below, large packets go to the Bulk class. ' +
                          'TCP: packets above the small size go to the Bulk class. ' +
                          'Large packets on a priority port are transfers (updates, downloads inside the ' +
                          'application), not real-time traffic. Upload is judged per packet, download on ' +
                          'the average size of what the connection receives (Bulk above the medium size ' +
                          'and 1 MB). Leave it off for cloud streaming or remote desktop. Off by default.');

        o = s.taboption('tab_dscp', form.Value, 'priority_size_small',
            _('Small packet size (bytes)'));
        o.datatype    = 'range(1,1498)';
        o.placeholder = '160';
        o.default     = '160';
        o.depends('priority_size_tiers', '1');
        o.description = _('Packets up to this size keep the priority class (160 covers most ' +
                          'real-time state updates and voice frames).');

        o = s.taboption('tab_dscp', form.Value, 'priority_size_medium',
            _('Medium packet size (bytes)'));
        o.datatype    = 'range(2,1499)';
        o.placeholder = '1300';
        o.default     = '1300';
        o.depends('priority_size_tiers', '1');
        o.validate    = function(section_id, value) {
            var small = parseInt(this.section.formvalue(section_id, 'priority_size_small') || '160', 10);
            if (value && parseInt(value, 10) <= small)
                return _('Must be larger than the small packet size.');
            return true;
        };
        o.description = _('UDP packets between the small size and this size get the medium class; ' +
                          'larger ones go to the Bulk class.');

        o = s.taboption('tab_dscp', form.ListValue, 'priority_medium_dscp',
            _('DSCP for medium UDP packets'));
        o.value('cs4',  _('CS4 — Real-time interactive (→ Voice tier)'));
        o.value('af41', _('AF41 — Interactive video (→ Video tier)'));
        o.value('cs3',  _('CS3 — Broadcast / Signaling (→ Video tier)'));
        o.value('af21', _('AF21 — Low-latency data (→ Video tier)'));
        o.value('cs0',  _('CS0 — Default (→ Best Effort)'));
        o.default     = 'cs4';
        o.depends('priority_size_tiers', '1');

        // ==== Bulk ====
        o = s.taboption('tab_dscp', form.Flag, 'bulk_enable',
            _('Enable bulk traffic classification'));
        o.default     = '0';
        o.rmempty     = false;
        o.description = _('Rule 3 of 4. Marks the web traffic of the priority devices above, ' +
                          'on the Bulk port lists below, with the Bulk DSCP value. ' +
                          'The default TCP list covers plain HTTP and leaves 443 to the ' +
                          'Big HTTPS Auto-Downgrade, so HTTPS pages stay responsive while ' +
                          'large downloads are deprioritized. QUIC (UDP 443) follows the ' +
                          'Bulk UDP ports below. On these ports, this rule wins over rules 1 and 2.');

        o = s.taboption('tab_dscp', form.ListValue, 'bulk_dscp',
            _('Bulk traffic DSCP'));
        o.value('cs1',  _('CS1 — Background / Bulk ★ recommended'));
        o.value('lephb',_('LEPHB — Lower Effort PHB (RFC8622, modern bulk)'));
        o.value('af11', _('AF11 — Low-priority data (→ Best Effort tier, no deprioritization)'));
        o.value('af12', _('AF12 — Low-priority data, medium drop (→ Best Effort tier)'));
        o.value('af13', _('AF13 — Low-priority data, high drop (→ Best Effort tier)'));
        o.value('cs0',  _('CS0 — Default (→ Best Effort, no deprioritization)'));
        o.default     = 'cs1';
        o.rmempty     = true;
        o.depends('bulk_enable', '1');
        o.description = _('DSCP value applied to bulk download traffic from priority devices. ' +
                          'CS1 is the classical choice. LEPHB (RFC8622) is the modern equivalent ' +
                          'specifically designed for "scavenger" traffic that yields to everything else.');

        o = s.taboption('tab_dscp', form.Value, 'bulk_tcp_ports',
            _('Bulk TCP ports'));
        o.placeholder = '80,8080';
        o.rmempty     = true;
        o.depends('bulk_enable', '1');
        o.validate    = validatePortList;
        o.description = _('TCP ports of the priority devices sent to the Bulk DSCP. ' +
                          'Leave 443 out to let Big HTTPS Auto-Downgrade below decide ' +
                          'per packet, so ordinary browsing stays responsive while large ' +
                          'downloads are deprioritized. Empty falls back to the Browsing ' +
                          'TCP ports, the pre-1.8.0 behaviour.');

        o = s.taboption('tab_dscp', form.Value, 'bulk_udp_ports',
            _('Bulk UDP ports'));
        o.placeholder = '';
        o.rmempty     = true;
        o.depends('bulk_enable', '1');
        o.validate    = validatePortList;
        o.description = _('UDP ports of the priority devices sent to the Bulk DSCP. ' +
                          'Empty falls back to the Browsing UDP ports, 443 by default: all ' +
                          'QUIC traffic of those devices then goes to Bulk, web pages included. ' +
                          'To leave QUIC alone, enter a port you do not use, such as 9.');

        // ==== Big HTTPS auto-downgrade ====
        o = s.taboption('tab_dscp', form.Flag, 'big_https_downgrade',
            _('Enable big HTTPS auto-downgrade'));
        o.default     = '1';
        o.rmempty     = false;
        o.depends('bulk_enable', '1');
        o.description = _('Downgrades large HTTPS packets (&gt;1000 bytes) from priority devices ' +
                          'to the Bulk DSCP value, and every packet of an HTTPS connection above ' +
                          'the web connection limit below, so that large downloads follow. ' +
                          'It has no effect on ports already listed above, so keep 443 out of ' +
                          'the Bulk TCP ports for it to do anything.');

        // ==== Browsing ====
        o = s.taboption('tab_dscp', form.Flag, 'browsing_enable',
            _('Enable web browsing classification'));
        o.default     = '0';
        o.rmempty     = false;
        o.description = _('Rule 4 of 4. Applies a DSCP to web traffic (HTTP/HTTPS/QUIC) that ' +
                          'is still unmarked (CS0) — in practice every device on the LAN except ' +
                          'a priority device whose traffic the rules above have already matched.');

        o = s.taboption('tab_dscp', form.Value, 'browsing_tcp_ports',
            _('Browsing TCP ports'));
        o.placeholder = '80,8080,443';
        o.rmempty     = true;
        o.depends('browsing_enable', '1');
        o.validate    = validatePortList;
        o.description = _('TCP ports for web traffic (HTTP, HTTPS).');

        o = s.taboption('tab_dscp', form.Value, 'browsing_udp_ports',
            _('Browsing UDP ports'));
        o.placeholder = '443';
        o.rmempty     = true;
        o.depends('browsing_enable', '1');
        o.validate    = validatePortList;
        o.description = _('UDP ports for web traffic (QUIC/HTTP3).');

        o = s.taboption('tab_dscp', form.ListValue, 'browsing_dscp',
            _('Browsing DSCP'));
        o.value('af31', _('AF31 — Multimedia streaming (→ Video tier, highest browsing prio)'));
        o.value('af21', _('AF21 — Low-latency web (→ Video tier, default)'));
        o.value('af22', _('AF22 — Low-latency web medium drop (→ Video tier)'));
        o.value('af23', _('AF23 — Low-latency web high drop (→ Video tier)'));
        o.value('cs3',  _('CS3 — Broadcast (→ Video tier)'));
        o.value('cs2',  _('CS2 — OAM (→ Video tier)'));
        o.value('cs0',  _('CS0 — Default (→ Best Effort, no marking benefit)'));
        o.value('af13', _('AF13 — Low-priority data, high drop (→ Best Effort tier)'));
        o.value('af12', _('AF12 — Low-priority data, medium drop (→ Best Effort tier)'));
        o.value('af11', _('AF11 — Low-priority data (→ Best Effort tier) ★ real-time first'));
        o.value('cs1',  _('CS1 — Background / Bulk (→ Bulk tier)'));
        o.value('lephb',_('LEPHB — Lower Effort PHB (RFC8622, → Bulk tier, modern)'));
        o.default     = 'af21';
        o.rmempty     = true;
        o.depends('browsing_enable', '1');
        o.description = _('DSCP value applied to web browsing traffic. ' +
                          '<br><b>Tier mapping (diffserv4):</b> ' +
                          'AF2x/AF3x/CS2/CS3 → Video • CS0/AF1x → Best Effort • CS1/LEPHB → Bulk. ' +
                          '<br><b>For real-time-first setups:</b> use AF11 to keep browsing in Best Effort, ' +
                          'below the Video and Voice tiers. ' +
                          '<br><b>For browsing-priority setups:</b> use AF21 (default) to boost web ' +
                          'over bulk downloads. ' +
                          '<br><b>For deprioritization:</b> use CS1 or LEPHB to push browsing below ' +
                          'Best Effort.');

        // ==== Web connection limit (Big HTTPS and Browsing) ====
        o = s.taboption('tab_dscp', form.Value, 'web_max_mb',
            _('Web connection limit (MB)'));
        o.datatype    = 'and(uinteger,range(0,999999))';
        o.default     = '2';
        o.placeholder = '2';
        o.rmempty     = false;
        o.depends('browsing_enable', '1');
        o.depends({ 'bulk_enable': '1', 'big_https_downgrade': '1' });
        o.description = _('Data a web connection may transfer, both directions added, while ' +
                          'still treated as browsing. Above it, the connection is a transfer: ' +
                          'it loses the Browsing DSCP (Best Effort), or goes to the Bulk DSCP on ' +
                          'a priority device with Big HTTPS on. 0 disables the limit.');

        // ==== Network-wide services (2.0.0) ====
        o = s.taboption('tab_dscp', form.DummyValue, '_svc_header');
        o.rawhtml = true;
        o.cfgvalue = function() {
            return '<strong>' + _('Network-wide services') + '</strong><br>' +
                   _('These apply to every device on the network. Each one only marks traffic that ' +
                     'is still CS0, so a mark set by an application or by the priority rules is kept. ' +
                     'Traffic is recognized by its port: an application that falls back to port 443 is ' +
                     'treated as web traffic, and the content of a VPN cannot be told apart. ' +
                     'All off by default.');
        };

        o = s.taboption('tab_dscp', form.ListValue, 'svc_icmp_dscp',
            _('ICMP (ping)'));
        o.value('cs0',  _('Not marked'));
        o.value('cs3',  _('CS3 — Broadcast / Signaling (→ Video tier)'));
        o.value('cs5',  _('CS5 — Signaling (→ Voice tier)'));
        o.default     = 'cs0';
        o.description = _('Only changes the ping itself: a marked ping shows the latency of its own ' +
                          'tier, not the latency of your applications.');

        o = s.taboption('tab_dscp', form.Flag, 'svc_dns',
            _('DNS and NTP → CS3'));
        o.default     = '0';
        o.rmempty     = false;
        o.description = _('UDP: DNS 53, DNS over QUIC 853, mDNS 5353, NTP 123. TCP: DNS 53, DNS over TLS 853. ' +
                          'DNS over HTTPS uses port 443 and is treated as web traffic.');

        o = s.taboption('tab_dscp', form.Flag, 'svc_ssh',
            _('SSH → AF41'));
        o.default     = '0';
        o.rmempty     = false;
        o.description = _('TCP 22, for remote administration sessions. File transfers over SSH (scp, sftp) ' +
                          'get the same class, unless the SSH client marks them itself.');

        o = s.taboption('tab_dscp', form.Flag, 'svc_conferencing',
            _('Video conferencing → AF41'));
        o.default     = '0';
        o.rmempty     = false;
        o.description = _('Audio, video and screen sharing of these applications: ' +
                          '<br><b>Teams:</b> UDP 3478-3481, 50000-50059 ' +
                          '<br><b>Zoom:</b> UDP 3478-3479, 8801-8810; TCP 8801-8802 ' +
                          '<br><b>Webex:</b> UDP 5004, 9000; TCP 5004 ' +
                          '<br><b>Google Meet:</b> UDP 3478, 19302-19309 ' +
                          '<br><b>TURN over TLS:</b> TCP 5349 ' +
                          '<br>For another application, add your device and its ports to the Priority UDP rule above.');

        o = s.taboption('tab_dscp', form.Flag, 'svc_live_video',
            _('Live broadcasting (RTMP) → AF41'));
        o.default     = '0';
        o.rmempty     = false;
        o.description = _('For a live stream you send, from OBS for example: TCP 1935-1936 (RTMP) and ' +
                          '2935-2936 (RTMPS). Services that receive RTMPS on port 443, such as ' +
                          'YouTube, are treated as web traffic. Watching video is web traffic too.');

        o = s.taboption('tab_dscp', form.Flag, 'svc_voip',
            _('SIP signalling and Wi-Fi calling → EF'));
        o.default     = '0';
        o.rmempty     = false;
        o.description = _('<b>SIP phones:</b> UDP and TCP 5060-5061, the call setup. The voice itself (RTP) ' +
                          'uses other ports: it is prioritized if the phone marks it, otherwise add the phone and ' +
                          'the RTP range given by it or your provider to the Priority UDP rule above. ' +
                          '<br><b>Wi-Fi calling:</b> UDP 500, 4500, voice included. Any other IPsec VPN ' +
                          'uses the same ports and gets the same class, downloads included.');


        // ==================================================================
        // Tab: Basic Settings
        // ==================================================================

        o = s.taboption('tab_basic', form.Flag, 'enabled',
            _('Enable this SQM instance.'));
        o.rmempty = false;
        o.write   = L.bind(function(section, value) {
            if (value === '1') {
                this.handleEnableSQM();
                ui.addNotification(null, E('p', _('The SQM GUI has just enabled the sqm initscript on your behalf. ' +
                    'Remember to disable the sqm initscript manually under System → Startup if this was not intended.')));
            }
            return uci.set('sqm', section, 'enabled', value);
        }, this);

        o = s.taboption('tab_basic', widgets.DeviceSelect, 'interface',
            _('Interface name'));
        o.rmempty = false;

        o = s.taboption('tab_basic', form.Value, 'download',
            _('Download speed (ingress)'),
            _('Speed in kbit/s. Set to 0 to disable ingress shaping.'));
        o.datatype = 'and(uinteger,min(0))';
        o.rmempty  = false;

        o = s.taboption('tab_basic', form.Value, 'upload',
            _('Upload speed (egress)'),
            _('Speed in kbit/s. Set to 0 to disable egress shaping.'));
        o.datatype = 'and(uinteger,min(0))';
        o.rmempty  = false;

        o = s.taboption('tab_basic', form.Flag, 'debug_logging',
            _('Enable debug logging'),
            _('Write logs to /var/run/sqm/${Interface_name}.[start|stop]-sqm.log'));
        o.rmempty = false;

        o = s.taboption('tab_basic', form.ListValue, 'verbosity',
            _('Log verbosity'),
            _('Controls SQM output detail in syslog.'));
        o.value('0',  _('Silent'));
        o.value('1',  _('Error'));
        o.value('2',  _('Warning'));
        o.value('5',  _('Info (default)'));
        o.value('8',  _('Debug'));
        o.value('10', _('Trace'));
        o.default = '5';

        // ==================================================================
        // Tab: Queue Discipline
        // ==================================================================

        o = s.taboption('tab_qdisc', form.ListValue, 'qdisc',
            _('Queueing discipline'),
            _('Available qdiscs on this system. Restart the router after installing a new qdisc.'));
        for (var i = 0; i < qdiscs.length; i++) {
            o.value(qdiscs[i].name);
        }
        o.default  = 'cake';
        o.rmempty  = false;

        var qosDesc = '';
        o = s.taboption('tab_qdisc', form.ListValue, 'script',
            _('Queue setup script'));
        for (i = 0; i < scripts.length; i++) {
            o.value(scripts[i][0]);
            qosDesc += '<p><b>' + scripts[i][0] + ':</b><br />';
            qosDesc += scripts[i][1] ? scripts[i][1] + '</p>' : _('No help text') + '</p>';
        }
        o.default     = 'piece_of_cake.qos';
        o.rmempty     = false;
        o.description = qosDesc;

        o = s.taboption('tab_qdisc', form.Flag, 'qdisc_advanced',
            _('Advanced Configuration'),
            _('Advanced options are only used when this box is checked.'));
        o.default = false;

        o = s.taboption('tab_qdisc', form.ListValue, 'squash_dscp',
            _('Squash DSCP (ingress)'),
            _('Squash DSCP markings on inbound packets.'));
        o.value('1', 'SQUASH');
        o.value('0', 'DO NOT SQUASH');
        o.default = '1';
        o.depends('qdisc_advanced', '1');

        o = s.taboption('tab_qdisc', form.ListValue, 'squash_ingress',
            _('Ignore DSCP (ingress)'),
            _('Ignore DSCP markings on inbound packets.'));
        o.value('1', _('Ignore'));
        o.value('0', _('Allow'));
        o.default = '1';
        o.depends('qdisc_advanced', '1');

        o = s.taboption('tab_qdisc', form.ListValue, 'ingress_ecn',
            _('ECN (ingress)'),
            _('Explicit congestion notification on inbound packets.'));
        o.value('ECN',   'ECN (' + _('default') + ')');
        o.value('NOECN', 'NOECN');
        o.default = 'ECN';
        o.depends('qdisc_advanced', '1');

        o = s.taboption('tab_qdisc', form.ListValue, 'egress_ecn',
            _('ECN (egress)'),
            _('Explicit congestion notification on outbound packets.'));
        o.value('NOECN', 'NOECN (' + _('default') + ')');
        o.value('ECN',   'ECN');
        o.default = 'NOECN';
        o.depends('qdisc_advanced', '1');

        o = s.taboption('tab_qdisc', form.Flag, 'qdisc_really_really_advanced',
            _('Dangerous Configuration'),
            _('Dangerous options — only active when checked.'));
        o.default = false;
        o.depends('qdisc_advanced', '1');

        o = s.taboption('tab_qdisc', form.Value, 'ilimit',
            _('Hard queue limit (ingress)'),
            _('Hard limit on ingress queues; leave empty for default.'));
        o.datatype = 'and(uinteger,min(0))';
        o.depends('qdisc_really_really_advanced', '1');

        o = s.taboption('tab_qdisc', form.Value, 'elimit',
            _('Hard queue limit (egress)'),
            _('Hard limit on egress queues; leave empty for default.'));
        o.datatype = 'and(uinteger,min(0))';
        o.depends('qdisc_really_really_advanced', '1');

        o = s.taboption('tab_qdisc', form.Value, 'itarget',
            _('Latency target (ingress)'),
            _('e.g. 5ms [s, ms, or us]; leave empty for automatic selection.'));
        o.datatype = 'string';
        o.depends('qdisc_really_really_advanced', '1');

        o = s.taboption('tab_qdisc', form.Value, 'etarget',
            _('Latency target (egress)'),
            _('e.g. 5ms [s, ms, or us]; leave empty for automatic selection.'));
        o.datatype = 'string';
        o.depends('qdisc_really_really_advanced', '1');

        o = s.taboption('tab_qdisc', form.Value, 'iqdisc_opts',
            _('Qdisc options (ingress)'),
            _('Advanced option string passed to the ingress qdisc; no error checking, use carefully.'));
        o.depends('qdisc_really_really_advanced', '1');

        o = s.taboption('tab_qdisc', form.Value, 'eqdisc_opts',
            _('Qdisc options (egress)'),
            _('Advanced option string passed to the egress qdisc; no error checking, use carefully.'));
        o.depends('qdisc_really_really_advanced', '1');

        // ==================================================================
        // Tab: Link Layer Adaptation
        // ==================================================================

        o = s.taboption('tab_linklayer', form.ListValue, 'linklayer',
            _('Link layer'),
            _('Which link layer technology to account for.'));
        o.value('none',     'none (' + _('default') + ')');
        o.value('ethernet', _('Ethernet with overhead (e.g. VDSL2)'));
        o.value('atm',      _('ATM (e.g. ADSL1, ADSL2, ADSL2+)'));
        o.default = 'none';

        o = s.taboption('tab_linklayer', form.Value, 'overhead',
            _('Per Packet Overhead (bytes)'));
        o.datatype = 'and(integer,min(-1500))';
        o.default  = 0;
        o.depends('linklayer', 'ethernet');
        o.depends('linklayer', 'atm');

        o = s.taboption('tab_linklayer', form.Flag, 'linklayer_advanced',
            _('Advanced Link Layer Options'),
            _('Only needed if MTU > 1500.'));
        o.depends('linklayer', 'ethernet');
        o.depends('linklayer', 'atm');

        o = s.taboption('tab_linklayer', form.Value, 'tcMTU',
            _('Maximum packet size'),
            _('tcMTU (bytes); must be ≥ interface MTU + overhead.'));
        o.datatype = 'and(uinteger,min(0))';
        o.default  = 2047;
        o.depends('linklayer_advanced', '1');

        o = s.taboption('tab_linklayer', form.Value, 'tcTSIZE',
            _('Rate table size'),
            _('TSIZE entries; for ATM use TSIZE = (tcMTU + 1) / 16.'));
        o.datatype = 'and(uinteger,min(0))';
        o.default  = 128;
        o.depends('linklayer_advanced', '1');

        o = s.taboption('tab_linklayer', form.Value, 'tcMPU',
            _('Minimum packet size'),
            _('MPU (bytes); must be > 0 for Ethernet size tables.'));
        o.datatype = 'and(uinteger,min(0))';
        o.default  = 0;
        o.depends('linklayer_advanced', '1');

        o = s.taboption('tab_linklayer', form.ListValue, 'linklayer_adaptation_mechanism',
            _('Link layer adaptation mechanism'),
            _('Which mechanism to use; for testing only.'));
        o.value('default',     'default (' + _('default') + ')');
        o.value('cake',        'cake');
        o.value('htb_private', 'htb_private');
        o.value('tc_stab',     'tc_stab');
        o.default = 'default';
        o.depends('linklayer_advanced', '1');

        return m.render();
    }
});
