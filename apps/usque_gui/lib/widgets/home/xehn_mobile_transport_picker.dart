import 'package:flutter/material.dart';

import '../../models/app_models.dart';
import '../../state/app_controller.dart';
import '../../xehn_transport_modes.dart';
import '../../xehn_warp_endpoint_scan.dart';

/// Actual Android-mode selector: three working MASQUE base transports, and
/// clearly marked information/actions for protocols needing other engines.
/// No fake success statuses or silent changes of chain exit are allowed.
///
/// M6-R4 item 1: the section used to occupy a large block of the phone home
/// screen (title + three chips + hint + an extra-modes expander). It is now
/// a single summary row — current mode at a glance — with the mode chips and
/// the extra-protocol list behind one tap. Selection, the connected guard,
/// and the extra-modes expander are unchanged.
class XehnMobileTransportPicker extends StatefulWidget {
  const XehnMobileTransportPicker({
    required this.controller,
    required this.onOpenChain,
    super.key,
  });

  final AppController controller;
  final VoidCallback onOpenChain;

  @override
  State<XehnMobileTransportPicker> createState() =>
      _XehnMobileTransportPickerState();
}

class _XehnMobileTransportPickerState extends State<XehnMobileTransportPicker> {
  bool _saving = false;
  bool _expanded = false;
  bool _scanning = false;

  Future<void> _scanEndpoints() async {
    if (_scanning) return;
    setState(() => _scanning = true);
    final results = await scanXehnWarpEndpoints();
    if (!mounted) return;
    setState(() => _scanning = false);
    if (results.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('未发现可用 WARP WireGuard 端点，请确认已断开 VPN 并检查物理网络'),
        ),
      );
      return;
    }
    final best = results.first;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('WARP WireGuard 节点延迟'),
        content: SizedBox(
          width: 320,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('真实握手测速 · 已缓存 6 小时\n最优 ${best.endpoint} · ${best.rttMs} ms'),
              const SizedBox(height: 8),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: results.length > 10 ? 10 : results.length,
                  itemBuilder: (context, index) {
                    final item = results[index];
                    return ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Text('#${index + 1}'),
                      title: Text(
                        item.endpoint,
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 13,
                        ),
                      ),
                      trailing: Text('${item.rttMs} ms'),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('完成'),
          ),
        ],
      ),
    );
  }

  Future<void> _apply(XehnMobileMode mode) async {
    if (_saving || !mode.nativeBaseAvailable) return;
    final app = widget.controller;
    if (app.networkShortcutsLocked ||
        app.snapshot.isConnected ||
        app.snapshot.isTransitional) {
      return;
    }
    final profile = app.activeProfile;
    final zeroTrust =
        app.identityStatus(profile.id).provider == IdentityProvider.zeroTrust;
    final updated = planXehnMobileMode(
      profile,
      mode,
      automaticEndpointsAvailable:
          app.engineCapabilities?.automaticEndpoints ?? false,
      isZeroTrust: zeroTrust,
    );
    setState(() => _saving = true);
    try {
      // Shared Usque settings path serializes and confirms this edit.
      // Do not call a second VPN engine or change the VPN Gate country.
      final saved = await app.saveNetwork(updated);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            saved ? '已保存 ${mode.label}，下次连接生效' : '未能确认模式已保存，请检查设置状态',
          ),
        ),
      );
    } on Object {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('保存失败，当前模式保持不变')));
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: widget.controller,
    builder: (context, _) {
      final app = widget.controller;
      final profile = app.activeProfile;
      final selected = XehnMobileMode.fromProfile(profile);
      final locked =
          _saving ||
          app.networkShortcutsLocked ||
          app.snapshot.isConnected ||
          app.snapshot.isTransitional;
      final chainAvailable =
          app.engineCapabilities?.chainWarpWireguard ?? false;
      final colors = Theme.of(context).colorScheme;
      final connected = app.snapshot.isConnected || app.snapshot.isTransitional;
      // fromProfile is null when the profile's data plane is not the WARP
      // base tunnel; the section then has no current WARP mode to show.
      final modeLabel = selected?.label ?? '当前非 WARP 基础隧道';
      return Card(
        key: const ValueKey('xehn-android-transport-selector'),
        margin: const EdgeInsets.only(bottom: 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            InkWell(
              key: const ValueKey('xehn-transport-summary'),
              borderRadius: BorderRadius.circular(12),
              onTap: () => setState(() => _expanded = !_expanded),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 10,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Text(
                            '连接模式 · WARP 基础隧道',
                            style: TextStyle(fontWeight: FontWeight.w700),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            connected && selected != null
                                ? '$modeLabel · 连接中，修改需先断开'
                                : modeLabel,
                            style: TextStyle(
                              fontSize: 12,
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Icon(
                      _expanded ? Icons.expand_less : Icons.expand_more,
                      size: 20,
                      color: colors.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
            ),
            if (_expanded)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 2, 14, 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Wrap(
                      spacing: 7,
                      runSpacing: 6,
                      children: [
                        for (final mode in XehnMobileMode.values.where(
                          (mode) => mode.nativeBaseAvailable,
                        ))
                          ChoiceChip(
                            key: ValueKey('xehn-transport-${mode.name}'),
                            label: Text(mode.label),
                            selected: mode == selected,
                            onSelected: locked
                                ? null
                                : (isSelected) {
                                    if (isSelected) _apply(mode);
                                  },
                          ),
                      ],
                    ),
                    const SizedBox(height: 5),
                    Text(
                      connected
                          ? '当前连接中。请先断开，再修改基础传输协议。'
                          : selected == XehnMobileMode.wireGuard
                          ? 'WireGuard 使用真实 WARP WireGuard 握手，并按 RTT 自动选择最快端点；请先在链式代理中生成或导入一份 WARP WireGuard 配置。'
                          : '自动优选由 Usque 竞争 HTTP/3 和 HTTP/2 可用接入点；不是仅凭旧 ping 排名。',
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                    if (selected == XehnMobileMode.wireGuard)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: OutlinedButton.icon(
                          key: const ValueKey('xehn-warp-scan-endpoints'),
                          onPressed: connected || _scanning
                              ? null
                              : _scanEndpoints,
                          icon: const Icon(Icons.speed, size: 18),
                          label: Text(_scanning ? '真实握手测速中…' : '一键优选端点'),
                        ),
                      ),
                    ExpansionTile(
                      // M6-R5: must be a PageStorageKey, not a plain
                      // ValueKey. The home page's CustomScrollView saves its
                      // scroll offset (a double) under the ancestor
                      // PageStorageKeys, and a keyless/ValueKey tile reads
                      // that same identifier as a bool in
                      // _ExpansibleState.initState — "type 'double' is not a
                      // subtype of type 'bool?'" — red-screening the page
                      // the first time the section is expanded after any
                      // scroll. (Same hazard the chain editor already
                      // guards with its own storage boundary.)
                      key: const PageStorageKey<String>(
                        'xehn-extra-transport-modes',
                      ),
                      tilePadding: EdgeInsets.zero,
                      title: const Text('更多备用协议'),
                      subtitle: const Text('区分基础隧道与二级出口'),
                      children: [
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('WARP via WireGuard · 二级出口'),
                          subtitle: const Text(
                            'Usque 已支持链式 WireGuard，但不能代替当前 MASQUE 基础隧道',
                          ),
                          trailing: chainAvailable
                              ? const Icon(Icons.chevron_right)
                              : const Icon(Icons.lock_outline),
                          onTap: chainAvailable ? widget.onOpenChain : null,
                        ),
                        for (final mode in [
                          XehnMobileMode.amneziaWg,
                          XehnMobileMode.gool,
                        ])
                          ListTile(
                            contentPadding: EdgeInsets.zero,
                            dense: true,
                            enabled: false,
                            title: Text('${mode.label} · 基础隧道待接入'),
                            subtitle: Text(mode.description),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
          ],
        ),
      );
    },
  );
}
