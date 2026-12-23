'use strict';
'require view';
'require form';
'require poll';
'require rpc';
'require uci';
'require fs';

var callServiceList = rpc.declare({
	object: 'service',
	method: 'list',
	params: ['name'],
	expect: { '': {} }
});

var STATE_LABEL = {
	bond: _('双线均衡（有线 + 5G 中继）'),
	wan: _('有线校园网'),
	wifi: _('5G 中继校园网'),
	cpe: _('CPE 保底'),
	none: _('等待网络恢复'),
	waiting: _('等待网络恢复'),
	stopped: _('已停止')
};

function safeText(v, fallback) {
	if (v === undefined || v === null || v === '')
		return fallback || '—';
	return String(v);
}

function fmtLocal(ts) {
	if (!ts)
		return _('未知');
	try {
		var d = new Date(ts * 1000);
		if (isNaN(d.getTime()))
			return String(ts);
		return d.toLocaleString();
	} catch (e) {
		return String(ts);
	}
}

function toNum(v) {
	var n = Number(v);
	return isFinite(n) && n >= 0 ? n : 0;
}

function fmtBytes(v) {
	v = toNum(v);
	var units = ['B', 'KB', 'MB', 'GB', 'TB'];
	var i = 0;
	while (v >= 1024 && i < units.length - 1) {
		v /= 1024;
		i++;
	}
	if (i === 0)
		return Math.round(v) + ' ' + units[i];
	return v.toFixed(v >= 100 ? 1 : 2) + ' ' + units[i];
}

function fmtTrafficLine(label, rx, tx) {
	rx = toNum(rx);
	tx = toNum(tx);
	return label + '：↓ ' + fmtBytes(rx) + ' / ↑ ' + fmtBytes(tx) +
		'（' + _('合计') + ' ' + fmtBytes(rx + tx) + '）';
}

function trafficBlock(o) {
	o = o || {};
	return [
		fmtTrafficLine(_('今日'), o.day_rx, o.day_tx),
		fmtTrafficLine(_('本月'), o.month_rx, o.month_tx),
		fmtTrafficLine(_('累计'), o.rx, o.tx)
	].join('\n');
}

function renderTraffic(tr) {
	if (!document.getElementById('drcom-traffic-wan'))
		return;
	if (!tr) {
		setText('drcom-traffic-wan', '—');
		setText('drcom-traffic-wifi', '—');
		setText('drcom-traffic-cpe', '—');
		setText('drcom-traffic-period', '—');
		setText('drcom-traffic-since', '—');
		return;
	}
	setText('drcom-traffic-wan', trafficBlock(tr.wan || tr.campus));
	setText('drcom-traffic-wifi', trafficBlock(tr.wifi));
	setText('drcom-traffic-cpe', trafficBlock(tr.cpe));
	setText('drcom-traffic-period', _('今日') + ' ' + safeText(tr.day) + ' · ' + _('本月') + ' ' + safeText(tr.month));
	setText('drcom-traffic-since', tr.since ? fmtLocal(tr.since) : '—');
}

function setText(id, text) {
	var el = document.getElementById(id);
	if (el)
		el.textContent = text;
}

function isServiceRunning(res) {
	try {
		return !!(res['drcom']['instances']['drcom']['running']);
	} catch (e) {
		return false;
	}
}

function configEnabled() {
	var v = uci.get('drcom', 'main', 'enabled');
	if (v === undefined || v === null || v === '')
		return true;
	return v !== '0' && v !== 'false' && v !== false && v !== 0;
}

function setColor(id, color) {
	var el = document.getElementById(id);
	if (el)
		el.style.color = color || '';
}

function campusText(link) {
	if (!link)
		return _('未知');
	var parts = [link.online ? _('探测正常') : _('探测失败')];
	if (link.online && link.active)
		parts.push(_('已加入分流'));
	else if (link.online)
		parts.push(_('稳定观察中'));
	parts.push(safeText(link.ip, _('无 IP')));
	if (!link.online && link.next_login)
		parts.push(_('待重试'));
	return parts.join(' · ');
}

function campusColor(link) {
	if (!link)
		return '';
	if (link.active)
		return 'green';
	if (link.online)
		return 'orange';
	return 'red';
}

function refreshStatus() {
	return Promise.all([
		L.resolveDefault(callServiceList('drcom'), {}),
		L.resolveDefault(fs.read('/tmp/drcom.status.json'), ''),
		L.resolveDefault(fs.read('/tmp/drcom.log', 32768), '')
	]).then(function(results) {
		var running = isServiceRunning(results[0]);
		var enabled = configEnabled();
		var st = null;
		try {
			st = JSON.parse(results[1] || '{}');
		} catch (e) {
			st = null;
		}
		renderTraffic(st && st.traffic ? st.traffic : null);

		if (running) {
			setText('drcom-status-running', _('运行中'));
			setColor('drcom-status-running', 'green');
		} else if (!enabled) {
			setText('drcom-status-running', _('已关闭（在下方设置中停用）'));
			setColor('drcom-status-running', 'gray');
		} else {
			setText('drcom-status-running', _('未运行'));
			setColor('drcom-status-running', 'red');
		}

		if (!running || !st) {
			setText('drcom-status-state', '—');
			setText('drcom-status-share', '—');
			setText('drcom-status-wan', '—');
			setText('drcom-status-wifi', '—');
			setText('drcom-status-cpe', '—');
			setText('drcom-status-event', _('暂无数据'));
			setText('drcom-status-nextlogin', '—');
			setText('drcom-status-updated', '—');
		} else {
			var state = st.state || 'unknown';
			setText('drcom-status-state', STATE_LABEL[state] || state);
			setColor('drcom-status-state', (state === 'bond' || state === 'wan' || state === 'wifi') ? 'green' : (state === 'cpe' ? 'orange' : 'red'));
			var share = Number(st.wan_share);
			if (isFinite(share) && share >= 0 && share <= 100)
				setText('drcom-status-share', _('有线') + ' ' + share + '% / ' + _('5G 中继') + ' ' + (100 - share) + '%');
			else
				setText('drcom-status-share', '—');

			var links = st.links || {};
			setText('drcom-status-wan', campusText(links.wan));
			setColor('drcom-status-wan', campusColor(links.wan));
			if (st.wifi_enabled === 0) {
				setText('drcom-status-wifi', _('未启用') + ' · ' + safeText(links.wifi && links.wifi.ip, _('无 IP')));
				setColor('drcom-status-wifi', 'gray');
			} else {
				setText('drcom-status-wifi', campusText(links.wifi));
				setColor('drcom-status-wifi', campusColor(links.wifi));
			}

			var cpe = st.cpe_online ? _('在线') : _('离线');
			cpe += ' · ' + safeText(st.cpe_ip, _('无 IP'));
			setText('drcom-status-cpe', cpe);
			setColor('drcom-status-cpe', st.cpe_online ? 'green' : 'red');

			setText('drcom-status-event', safeText(st.last_event));
			setText('drcom-status-updated', fmtLocal(st.updated));

			var rem = null;
			if (typeof st.next_login_in === 'number' && isFinite(st.next_login_in))
				rem = st.next_login_in;
			else if (st.next_login && st.updated)
				rem = st.next_login - st.updated;
			else if (st.next_login)
				rem = st.next_login - Math.floor(Date.now() / 1000);

			if (rem !== null && rem > 0)
				setText('drcom-status-nextlogin', _('约') + ' ' + rem + ' ' + _('秒后'));
			else if (st.next_login)
				setText('drcom-status-nextlogin', _('即将进行'));
			else
				setText('drcom-status-nextlogin', '—');
		}

		var logEl = document.getElementById('drcom-status-log');
		if (logEl) {
			var lines = (results[2] || '').replace(/\r/g, '').split('\n');
			while (lines.length && lines[lines.length - 1] === '')
				lines.pop();
			logEl.textContent = lines.length ? lines.slice(-25).join('\n') : _('暂无日志');
			logEl.scrollTop = logEl.scrollHeight;
		}
	}).catch(function(e) {
		setText('drcom-status-event', _('读取状态失败'));
	});
}

function statusRow(title, id) {
	return E('div', { 'class': 'cbi-value' }, [
		E('label', { 'class': 'cbi-value-title' }, title),
		E('div', { 'class': 'cbi-value-field', 'id': id }, '—')
	]);
}

function trafficRow(title, id) {
	return E('div', { 'class': 'cbi-value' }, [
		E('label', { 'class': 'cbi-value-title' }, title),
		E('div', {
			'class': 'cbi-value-field',
			'id': id,
			'style': 'white-space:pre-line;line-height:1.6'
		}, '—')
	]);
}

function addStatusSection(m, wanDev, wifiDev, cpeDev) {
	var s = m.section(form.TypedSection);
	s.anonymous = true;
	s.render = function() {
		poll.add(refreshStatus, 3);
		return E('div', { 'id': 'drcom-status-panels' }, [
			E('div', { 'class': 'cbi-section', 'id': 'drcom-status-panel' }, [
				E('h3', {}, _('运行状态')),
				statusRow(_('服务状态'), 'drcom-status-running'),
				statusRow(_('当前线路'), 'drcom-status-state'),
				statusRow(_('新连接分流比例'), 'drcom-status-share'),
				statusRow(_('有线校园网（' + wanDev + '）'), 'drcom-status-wan'),
				statusRow(_('5G 中继校园网（' + wifiDev + '）'), 'drcom-status-wifi'),
				statusRow(_('CPE 探测（' + cpeDev + '）'), 'drcom-status-cpe'),
				statusRow(_('最近事件'), 'drcom-status-event'),
				statusRow(_('下次登录尝试'), 'drcom-status-nextlogin'),
				statusRow(_('状态更新时间'), 'drcom-status-updated'),
				E('div', { 'class': 'cbi-value' }, [
					E('label', { 'class': 'cbi-value-title' }, _('最近日志')),
					E('div', { 'class': 'cbi-value-field' },
						E('pre', {
							'id': 'drcom-status-log',
							'style': 'white-space:pre-wrap;max-height:300px;overflow:auto;font-size:12px;line-height:1.45;margin:0;'
						}, _('读取中…')))
				])
			]),
			E('div', { 'class': 'cbi-section', 'id': 'drcom-traffic-panel' }, [
				E('h3', {}, _('流量统计')),
				trafficRow(_('有线校园网（' + wanDev + '）'), 'drcom-traffic-wan'),
				trafficRow(_('5G 中继校园网（' + wifiDev + '）'), 'drcom-traffic-wifi'),
				trafficRow(_('CPE（' + cpeDev + '）'), 'drcom-traffic-cpe'),
				statusRow(_('统计周期'), 'drcom-traffic-period'),
				statusRow(_('统计起始'), 'drcom-traffic-since'),
				E('div', { 'class': 'cbi-value' }, [
					E('div', {
						'class': 'cbi-value-field',
						'style': 'color:#777;font-size:12px;line-height:1.6;'
					}, _('按网卡实际收发的字节统计（含协议开销、探测和管理流量）；↓ 为下行、↑ 为上行。今日、本月按路由器本地日期，累计自首次启用统计起计算。统计数据保存在路由器，重启不丢失。'))
				])
			])
		]);
	};
}

return view.extend({
	load: function() {
		return uci.load('drcom');
	},

	render: function() {
		var m, s, o;

		m = new form.Map('drcom', _('校园网自动切换'),
			_('有线 WAN 和 5G 中继各用一个校园网账号同时在线时，按设定比例对新连接做加权哈希分流（默认约 90% 走有线、10% 走 5G 中继）；任一路掉线自动由另一路承担，两条都不行则切到 USB CPE 保底；校园网重新登录并稳定 20 秒后才回到分流。保存并应用后守护进程会自动重启。'));

		s = m.section(form.NamedSection, 'main', 'drcom', _('基本设置'));
		s.addremove = false;

		o = s.option(form.Flag, 'enabled', _('启用自动切换与双线均衡'));
		o.rmempty = false;
		o.default = '1';
		o.description = _('关闭会停止守护进程并撤销所有切换规则，流量回到系统默认路由。');

		o = s.option(form.Value, 'username', _('有线校园网账号'));
		o.rmempty = false;
		o.placeholder = '学号 / 账号';
		o.description = _('有线 WAN 的 Dr.COM 账号（DDDDD 字段）。修改后点“保存并应用”立即生效。');

		o = s.option(form.Value, 'password', _('有线校园网密码'));
		o.password = true;
		o.rmempty = false;
		o.description = _('仅保存在路由器 /etc/config/drcom 中，不会写入日志。');

		o = s.option(form.Flag, 'wifi_enabled', _('启用 5G 中继校园网'));
		o.rmempty = false;
		o.default = '1';
		o.description = _('路由器 5G 无线同时连接校园网的 Wi-Fi 作为第二条校园线路（账号可与有线相同；SSID 用无线配置设置）。');

		o = s.option(form.Value, 'wifi_username', _('5G 中继校园网账号'));
		o.placeholder = '校园网账号（可与有线相同）';
		o.description = _('可以填与有线相同的账号：中继会按手机身份登录，参考学校实测可同账号多终端在线；若学校限制，请改用另一个账号。');

		o = s.option(form.Value, 'wifi_password', _('5G 中继校园网密码'));
		o.password = true;
		o.description = _('按 5G 中继账号保存，可与有线密码相同，不会写入日志。');

		o = s.option(form.ListValue, 'wan_share', _('有线校园网连接占比'));
		o.rmempty = false;
		o.default = '90';
		o.value('50', _('50% 有线 / 50% 5G 中继（均衡）'));
		o.value('60', _('60% 有线 / 40% 5G 中继'));
		o.value('70', _('70% 有线 / 30% 5G 中继'));
		o.value('80', _('80% 有线 / 20% 5G 中继'));
		o.value('90', _('90% 有线 / 10% 5G 中继（推荐）'));
		o.description = _('按每条新连接的哈希分到两条线：例如 90% 走 100M 有线、10% 走 5G 中继。比例越高，单连接越常走有线。只影响双线同时在线时的 IPv4 TCP/UDP 连接；保存并应用后自动生效。');

		var wanDev = uci.get('drcom', 'main', 'wan_device') || 'wan';
		var wifiDev = uci.get('drcom', 'main', 'wifi_device') || 'phy1-sta0';
		var cpeDev = uci.get('drcom', 'main', 'cpe_device') || 'usb0';
		addStatusSection(m, wanDev, wifiDev, cpeDev);

		return m.render();
	}
});
