'use strict';
'require view';
'require form';
'require uci';
'require ui';

// Private/reserved blocks, first and last address: 0/8, 10/8, 100.64/10, 127/8,
// 169.254/16, 172.16/12, 192.168/16, 224/3. Same list in serverrules.sh,
// luci.dscp, serverrules.js, connections.js and history.js.
var RESERVED_BLOCKS = [
    [ 0, 16777215 ], [ 167772160, 184549375 ], [ 1681915904, 1686110207 ],
    [ 2130706432, 2147483647 ], [ 2851995648, 2852061183 ],
    [ 2886729728, 2887778303 ], [ 3232235520, 3232301055 ],
    [ 3758096384, 4294967295 ]
];

// True when a range holds any private/reserved address: 192.0.0.0/8 is
// refused like 192.168.1.0/24, it would cut the LAN off from the router.
function touchesReserved(base, prefix) {
    var size = Math.pow(2, 32 - prefix);
    var first = Math.floor(base / size) * size, last = first + size - 1;
    return RESERVED_BLOCKS.some(function(r) { return first <= r[1] && last >= r[0]; });
}

return view.extend({

    load: function() {
        return Promise.all([
            uci.load('serverrules')
        ]);
    },

    render: function() {

        var m, s, o;

        m = new form.Map('serverrules', _('Server Rules'),
            _('Block remote server ranges (IPv4 CIDR) in both directions. Disabled rules act as labels only (shown in Connections and Server History).'));

        s = m.section(form.TypedSection, 'global', _('General'));
        s.anonymous = true;
        s.addremove = false;

        o = s.option(form.Flag, 'enabled', _('Enable blocking'),
            _('Off: no range is blocked, rules stay as labels.'));
        o.default = '1';
        o.rmempty = false;

        s = m.section(form.TypedSection, 'rule', _('Rules'));
        s.anonymous = true;
        s.addremove = true;

        o = s.option(form.Value, 'name', _('Name'));
        o.placeholder = 'Server_EU';
        // Mandatory: a rule without a name would only show its generated
        // section id (cfgXXXXXX) in Connections and Server History.
        o.rmempty = false;
        // Spaces become _ (same rule as the Ban / Label dialogs)
        o.validate = function(section_id, value) {
            if (!/^[A-Za-z0-9_ ]+$/.test(value || ''))
                return _('Letters, digits and _ only');
            return true;
        };
        o.write = function(section_id, value) {
            return form.Value.prototype.write.call(this, section_id,
                String(value).trim().replace(/\s+/g, '_'));
        };

        o = s.option(form.Flag, 'enabled', _('Enabled'));
        o.default = '1';

        o = s.option(form.DynamicList, 'range', _('IP Ranges'));
        o.placeholder = '203.0.113.0/24';
        // LuCI's own validation (red field and tooltip). No datatype: with
        // 'cidr4', LuCI hands only the prefix length over to validate().
        // serverrules.sh checks again.
        o.validate = function(section_id, value) {
            var m = String(value || '').match(/^(\d+)\.(\d+)\.(\d+)\.(\d+)\/(\d+)$/);
            if (!value)
                return true;
            if (!m || m.slice(1, 5).some(function(x) { return +x > 255; }) || +m[5] > 32)
                return _('Expecting: %s').format(_('valid IPv4 CIDR'));
            if (+m[5] < 8)
                return _('Range too wide: prefix must be /8 or longer');
            if (touchesReserved(m[1] * 16777216 + m[2] * 65536 + m[3] * 256 + +m[4], +m[5]))
                return _('Private or reserved range');
            return true;
        };
        // A rule without any range matches nothing: it is not kept. LuCI
        // calls remove() when the list ends up empty, so the whole rule goes.
        // Not when the rule was just added: "Add" saves the form silently
        // before anything is typed, with the name still empty.
        o.remove = function(section_id) {
            var nm = uci.get('serverrules', section_id, 'name');
            if (!nm)
                return form.DynamicList.prototype.remove.call(this, section_id);
            uci.remove('serverrules', section_id);
            ui.addNotification(null, E('p',
                _('Rule "%s" not saved: it has no valid IP range.').format(nm)), 'warning');
        };

        return m.render();
    }
});