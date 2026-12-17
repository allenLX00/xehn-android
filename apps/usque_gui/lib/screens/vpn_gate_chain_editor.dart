import 'dart:async';

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, kIsWeb, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../core/app_strings.dart';
import '../core/user_facing_errors.dart';
import '../models/app_models.dart';
import '../state/app_controller.dart';
import '../state/scenario_gate_leases.dart';
import '../widgets/chain_editor_layout.dart';
import '../widgets/common.dart';
import '../widgets/controller_selector.dart';
import '../widgets/desktop_shortcuts.dart';
import '../widgets/unsaved_changes_guard.dart';
import '../widgets/vpn_gate_filters.dart';
import '../widgets/vpn_gate_server_row.dart';
import '../widgets/vpn_gate_summary.dart';
import '../widgets/xehn_prescreen_score_label.dart';
import '../xehn_ffraud_prescreen.dart';
import '../xehn_gate_diagnostics.dart';
import '../xehn_gate_policy.dart';
import '../xehn_gate_preferences.dart';

typedef _GateView = ({
  String catalogId,
  ConnectionPhase phase,
  VpnGateStatus gate,
  ExitInfo exit,
  ChainExitStatus chain,
  bool tcpSupported,
  bool favoritesSupported,
  String? networkMessage,
  bool refreshingNetworkSettings,
});

/// M6-R6: label for the refresh mode the engine reports for the current/last
/// directory refresh. Null when the engine did not report one (older builds,
/// non-Android refreshes, unknown values).
String? xehnRefreshModeLabel(String? mode) => switch (mode) {
  'live' => '已连接 WARP 会话',
  'headless' => '临时 WARP 会话',
  'fast_fail' => '快速失败（WARP 未连接）',
  _ => null,
};

/// M6-R6: the failure banner for a failed directory refresh. Carries the
/// refresh mode plus the failure lines — which the engine formats with the
/// stage, the URL and the elapsed ms — instead of only the generic
/// "无法刷新服务器列表" text. The three facts together decide whether a
/// timeout was the headless WARP open or the fetch through it.
String xehnRefreshFailureBanner({
  required String genericError,
  required VpnGateDirectory directory,
}) {
  final lines = <String>[genericError];
  final mode = xehnRefreshModeLabel(directory.refreshMode);
  if (mode != null) lines.add('刷新方式：$mode');
  lines.addAll(directory.failures.take(3));
  return lines.join('\n');
}

/// VPN Gate source editor hosted by the shared chain proxy page.
class VpnGateChainEditor extends StatefulWidget {
  const VpnGateChainEditor({
    required this.controller,
    required this.chainPageBuilder,
    this.active = true,
    this.leaveGuardKey,
    this.now = DateTime.now,
    this.initialDraft,
    this.initialServer,
    this.initialEnabled,
    this.onDraftChanged,
    this.otherPending = false,
    this.draftProfile,
    this.onDraftSelected,
    this.preparedGateDraft,
    this.onDraftGateLease,
    this.retainedGateDraft,
    this.onRetainPreparedGate,
    super.key,
  });
  final AppController controller;
  final bool active;
  final GlobalKey<UnsavedChangesGuardState>? leaveGuardKey;
  final DateTime Function() now;

  /// The chain page owns the heading, enable switch and current connection.
  final ChainPageBuilder chainPageBuilder;

  /// A draft retained by the chain page from an earlier visit to this source.
  final VpnGateSettings? initialDraft;
  final VpnGateServer? initialServer;

  /// The chain page switch as the user last left it under another source.
  final bool? initialEnabled;

  /// Lets the chain page retain the draft across source switches.
  final void Function(VpnGateSettings draft, VpnGateServer? server)?
  onDraftChanged;

  /// Whether another source on the chain page holds an unapplied draft, so
  /// leaving the page still asks before discarding it.
  final bool otherPending;
  final UsqueProfile? draftProfile;
  final ValueChanged<UsqueProfile>? onDraftSelected;
  final ScenarioGateLease? preparedGateDraft;
  final ValueChanged<ScenarioGateLease?>? onDraftGateLease;
  final ScenarioGateLease? retainedGateDraft;
  final ValueChanged<ScenarioGateLease>? onRetainPreparedGate;

  /// Whether [draft] would change what is stored, seen from the chain page.
  static bool chainPending(UsqueProfile profile, VpnGateSettings draft) =>
      draft != chainBaseline(profile);

  /// The stored settings as the chain page sees them: the page switch belongs
  /// to the chain as a whole, and a server counts as selected only while
  /// VPN Gate is the stored source. Looking at this source while another one
  /// is stored is therefore not an edit; picking a server is.
  static VpnGateSettings chainBaseline(UsqueProfile profile) =>
      profile.chainSource == ChainSource.vpnGate
      ? profile.vpnGate.copyWith(enabled: profile.chainEnabled)
      : VpnGateSettings(enabled: profile.chainEnabled);

  @override
  State<VpnGateChainEditor> createState() => _VpnGateChainEditorState();
}

class _VpnGateChainEditorState extends State<VpnGateChainEditor>
    with WidgetsBindingObserver {
  late VpnGateSettings _draft, _baseline;
  VpnGateServer? _draftServer;
  VpnGateSettings? _preparedDraft;
  ScenarioGateLease? _scenePreparedDraft;
  VpnGateDirectory _directory = const VpnGateDirectory();
  // Directory text needs no persisted scroll offset. A storage boundary with
  // no descendant PageStorageKeys keeps its internal scrollables from sharing
  // the page's double offset or the failure tile's bool expansion state.
  final _directoryTextStorage = PageStorageBucket();
  Timer? _hourly, _poll, _ageTick;
  String _country = 'ALL';
  bool get _androidXehn =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  String? _xehnMobileProbeInfo;
  List<VpnGateServer>? _xehnShortlist;
  bool _xehnShowAll = false;

  /// M6-R7: fresh (<= 7 day) pre-screen scores/levels per node IP, for the
  /// per-row score label in the node list. Populated by _xehnAutoPick
  /// from the persisted caches after the pre-screen runs; an IP absent
  /// here is unmeasured, never a score.
  Map<String, int> _xehnFfraudScores = const {};
  Map<String, IpureLevel> _xehnIpureLevels = const {};
  FfraudPrescreenReport? _xehnPrescreenReport;
  bool get _showXehnShortlist =>
      _androidXehn && _xehnShortlist != null && !_xehnShowAll;
  List<VpnGateServer> get _visibleServers =>
      _showXehnShortlist ? _xehnShortlist! : _directory.servers;

  void _clearXehnShortlist() {
    _xehnShortlist = null;
    _xehnShowAll = false;
  }

  bool _xehnPicking = false;
  String? _xehnPickError;
  int _xehnPickGeneration = 0;
  String _xehnLastObserved = '';
  String? _xehnLockedCountry;
  int get _visibleTotal =>
      _androidXehn ? _directory.total.clamp(0, 1000).toInt() : _directory.total;
  XehnGatePreferences? _xehnPreferences;
  final XehnGateDiagnostics _xehnDiagnostics = XehnGateDiagnostics();
  bool _xehnTesting = false;
  int _xehnTestingDone = 0;
  int _xehnTestingTotal = 0;
  int _xehnTestingGeneration = 0;

  bool _favoritesOnly = false;
  String? _nodeOperation, _nodeError;
  String _nodeEpoch = '';
  int _offset = 0, _query = 0;
  int _refreshGeneration = 0;
  int _directoryRevision = 0;
  Future<void>? _refreshRequest;
  Timer? _refreshWatchdog;
  bool _ignoreRefreshStage = false;
  bool get _refreshActive =>
      _ownsRefresh || (!_ignoreRefreshStage && _directory.refreshing);

  void _armRefreshWatchdog(int generation) {
    if (!_androidXehn || _refreshWatchdog?.isActive == true) return;
    _refreshWatchdog = Timer(const Duration(seconds: 30), () {
      if (!mounted || generation != _refreshGeneration) return;
      unawaited(_failRefreshFromStatus(generation));
    });
  }

  /// M6-R6: the 30 s watchdog fires only when the native refresh has not
  /// reported back. Ask the engine once more for its current status so the
  /// banner can still carry the stage + ms + mode when the refresh did
  /// finish (failed) just before the watchdog; if it is still running, keep
  /// the generic timeout text plus the refresh mode, which the engine
  /// reports from the start of the attempt.
  Future<void> _failRefreshFromStatus(int generation) async {
    final generic = _controller.strings.get('gate_fetch_error');
    try {
      final value = await _controller
          .listVpnGate(statusOnly: true, limit: 1)
          .timeout(const Duration(seconds: 5));
      if (!mounted || generation != _refreshGeneration) return;
      if (!value.refreshing && value.refreshStage == 'failed') {
        _failRefresh(
          xehnRefreshFailureBanner(genericError: generic, directory: value),
        );
        return;
      }
      if (_refreshActive) {
        final mode = xehnRefreshModeLabel(value.refreshMode);
        _failRefresh(
          '$generic (30s timeout)${mode == null ? '' : '\n刷新方式：$mode'}',
        );
      }
    } on Object {
      if (mounted && generation == _refreshGeneration && _refreshActive) {
        _failRefresh('$generic (30s timeout)');
      }
    }
  }

  void _failRefresh(String message) {
    if (_androidXehn) _controller.gateRefreshFinished(false);
    _refreshWatchdog?.cancel();
    final pending = _refreshRequest;
    final controller = _controller;
    _refreshGeneration++;
    _query++;
    setState(() {
      _ownsRefresh = false;
      _ignoreRefreshStage = true;
      _loading = false;
      _cancellingRefresh = false;
      _fetchError = message;
    });
    _refreshRequest = null;
    unawaited(_stopRefresh(controller, pending).catchError((Object _) {}));
  }

  bool _cancellingRefresh = false;
  bool _loading = false,
      _pollingRefresh = false,
      _saving = false,
      _ownsRefresh = false,
      _appResumed = true;
  bool get _foreground => _appResumed && widget.active;
  bool _accepted = false;
  bool get _sceneDraft => widget.draftProfile != null;
  UsqueProfile get _profile => widget.draftProfile ?? _controller.activeProfile;
  ScenarioGateLease? _borrowedReference(VpnGateSettings selection) {
    if (!_sceneDraft || !selection.hasSelection) return null;
    final references = [
      widget.preparedGateDraft,
      widget.retainedGateDraft,
    ].whereType<ScenarioGateLease>().where((value) => value.matches(selection));
    return references
            .where(
              (value) =>
                  value.sourceEpoch ==
                  _controller.networkSettings.state?.sourceEpoch,
            )
            .firstOrNull ??
        references.firstOrNull;
  }

  bool _borrowed(VpnGateSettings selection) =>
      _borrowedReference(selection) != null;
  String? _fetchError, _saveError;
  VpnGateSettings get _stored => VpnGateChainEditor.chainBaseline(_profile);
  // A new settings snapshot can refresh a clean draft; it is not an edit.
  bool get _dirty => _draft != _baseline;
  AppController get _controller => widget.controller;

  /// Replaces the draft and reports it to the chain page.
  void _updateDraft(VpnGateSettings draft, VpnGateServer? server) {
    _draft = draft;
    _draftServer = server;
    widget.onDraftChanged?.call(draft, server);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (_androidXehn) _country = 'JP'; // Japan-first, still user-switchable.
    _baseline = _stored;
    _draft =
        widget.initialDraft ??
        _baseline.copyWith(enabled: widget.initialEnabled);
    _draftServer = widget.initialServer;
    _directoryRevision = _controller.gateDirectoryRevision;
    _controller.addListener(_settingsChanged);
    unawaited(_load(refreshIfOld: true));
    unawaited(_restoreXehnPreferences());
    if (!_androidXehn) {
      _hourly = Timer.periodic(const Duration(hours: 1), (_) {
        if (_foreground) unawaited(_refresh());
      });
    }
    _ageTick = Timer.periodic(const Duration(minutes: 1), (_) {
      if (_foreground) setState(() {});
    });
    _poll = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_foreground &&
          !_loading &&
          !_pollingRefresh &&
          _refreshRequest == null &&
          !_cancellingRefresh &&
          _nodeOperation == null &&
          _refreshActive) {
        unawaited(_pollRefresh());
      }
    });
  }

  Future<void> _restoreXehnPreferences() async {
    final originalCountry = _country;
    final generation = _xehnPickGeneration;
    final pref = await XehnGatePreferences.load();
    if (!mounted) return;
    _xehnPreferences = pref;
    _observeXehnConnection();
    if (_androidXehn &&
        generation == _xehnPickGeneration &&
        _country == originalCountry &&
        XehnGatePolicy.validCountry(pref.country) &&
        _country != pref.country) {
      setState(() {
        _country = pref.country;
        _offset = 0;
        _clearXehnShortlist();
        _xehnDiagnostics.resetNetworkProbes();
      });
      unawaited(_load());
    }
  }

  /// Real Usque connection status is the only success signal here. It is a
  /// successful VPN Gate tunnel, not proof of the public IP's ASN/IP type.
  void _observeXehnConnection() {
    final snapshot = _controller.snapshot;
    final gate = snapshot.vpnGate;
    final server = gate.server;
    // Remember only an observed final exit, not a socket/handshake alone.
    if (_xehnPreferences != null &&
        gate.connected &&
        server != null &&
        snapshot.isConnected &&
        snapshot.exit.ipv4 != null &&
        snapshot.exit.countryCode?.toUpperCase() ==
            server.countryCode?.toUpperCase() &&
        server.countryCode != null) {
      if (server.id == _xehnLastObserved) return;
      _xehnLastObserved = server.id;
      unawaited(_xehnPreferences!.rememberSuccess(server.id));
      final score = snapshot.exit.fraudScore;
      final ip = snapshot.exit.ipv4;
      if (score != null && ip != null) {
        unawaited(_xehnPreferences!.rememberPurity(ip, score));
      }
    } else {
      _xehnLastObserved = '';
    }
  }

  // The native runtime owns retries even after this editor is closed.
  Future<void> _xehnAutoPick({bool apply = false}) async {
    if (_xehnPicking ||
        _xehnTesting ||
        _saving ||
        _nodeOperation != null ||
        !_foreground ||
        !XehnGatePolicy.validCountry(_country)) {
      return;
    }
    if (_androidXehn && !_controller.snapshot.isConnected) {
      setState(() => _xehnPickError = '请先连接 WARP 基础隧道，再进行真实 WARP 路径测速。');
      return;
    }
    final country = _country;
    final generation = ++_xehnPickGeneration;
    final controller = _controller;
    final account = controller.activeProfile.id;
    final intent = controller.connectionIntent;
    bool current() =>
        mounted &&
        _foreground &&
        generation == _xehnPickGeneration &&
        _country == country &&
        identical(_controller, controller) &&
        controller.activeProfile.id == account &&
        controller.connectionIntent == intent;
    setState(() {
      _xehnPicking = true;
      _xehnPickError = null;
      _xehnMobileProbeInfo = null;
      _clearXehnShortlist();
    });
    controller.gateEditorOperations++;
    var selectedForApply = false;
    try {
      final pref = _xehnPreferences ?? await XehnGatePreferences.load();
      if (!current()) return;
      _xehnPreferences = pref;
      _xehnDiagnostics.resetNetworkProbes();
      final scores = <String, int>{};
      final levels = <String, String>{};
      final ranked = await _xehnDiagnostics.pickRegion(
        country,
        current,
        pref,
        scores,
        levels,
      );
      if (!current()) return;
      setState(() {
        _xehnShortlist = ranked;
        _xehnShowAll = false;
        _xehnFfraudScores = scores;
        _xehnIpureLevels = {
          for (final item in levels.entries)
            if (IpureLevel.fromName(item.value) case final value?)
              item.key: value,
        };
        _xehnPrescreenReport = FfraudPrescreenReport(
          ran: scores.isNotEmpty,
          ipureChecked: levels.length,
        );
      });
      if (ranked.isEmpty) {
        setState(() => _xehnPickError = '该地区暂无通过实测和预筛的 TCP 中继，请刷新目录或更换地区。');
        return;
      }
      _selectServer(ranked.first, automatic: true);
      final ms = _xehnDiagnostics.freshRtt(ranked.first.id);
      setState(
        () => _xehnMobileProbeInfo =
            '实测优选保留 ${ranked.length} 个同地区候选，首选延迟 ${ms ?? "—"} ms。'
            '${apply ? "正在准备应用。" : "点击应用生效。"}',
      );
      _xehnLockedCountry = country;
      await pref.setCountry(country);
      selectedForApply = apply && current() && !_sceneDraft;
    } on Object catch (error) {
      if (mounted && generation == _xehnPickGeneration) {
        setState(
          () => _xehnPickError =
              '实测优选未完成：${userFacingError(controller.strings, error)}。请确认 WARP 已连接且官方目录已刷新。',
        );
      }
    } finally {
      controller.gateEditorOperations--;
      if (mounted && generation == _xehnPickGeneration) {
        setState(() => _xehnPicking = false);
      }
    }
    if (selectedForApply && current()) {
      await _save();
    }
  }

  /// User-triggered diagnostics; bounded batches and timeouts avoid delaying
  /// the WARP connection itself. TCP-connect RTT is NOT an OpenVPN handshake.
  Future<void> _xehnTestBatch({
    required bool classify,
    List<VpnGateServer>? selected,
  }) async {
    if (_xehnTesting || _xehnPicking || !_foreground || _loading || _saving) {
      return;
    }
    final country = _country;
    final generation = ++_xehnTestingGeneration;
    final all = selected ?? _visibleServers;
    final input = all
        .where(
          (s) =>
              s.unsupportedReason == null &&
              (country == 'ALL' || s.countryCode == country),
        )
        .toList();
    final nodes = <VpnGateServer>[];
    final ips = <String>{};
    for (final node in input) {
      if (classify && !ips.add(node.ip)) continue;
      if (!classify && node.tcpPort == null) continue;
      nodes.add(node);
      if (nodes.length == XehnGateDiagnostics.maxPerPress) break;
    }
    if (nodes.isEmpty) return;
    // Native WARP probe requires one 2-letter country; "ALL" would mix
    // countries and fail the probe request. Fail visibly, never silently.
    if (_androidXehn && !classify && !XehnGatePolicy.validCountry(country)) {
      setState(() => _xehnPickError = '请先选择一个出口国家，再进行 WARP 路径测速。');
      return;
    }
    setState(() {
      _xehnTesting = true;
      _clearXehnShortlist();
      _xehnMobileProbeInfo = null;
      _xehnTestingDone = 0;
      _xehnTestingTotal = nodes.length;
    });
    final testingOwner = _controller;
    testingOwner.gateEditorOperations++;
    try {
      // Keep the XEHN TCP concurrency separate from the ISP API limit.
      final parallel = classify ? 2 : 8;
      for (var start = 0; start < nodes.length; start += parallel) {
        if (!mounted ||
            !_foreground ||
            generation != _xehnTestingGeneration ||
            _country != country) {
          break;
        }
        final group = nodes.skip(start).take(parallel).toList();
        if (classify) {
          await Future.wait(group.map(_xehnDiagnostics.classify));
        } else if (_androidXehn) {
          await _xehnDiagnostics.probeWarpBatch(group, country);
        } else {
          await Future.wait(group.map(_xehnDiagnostics.probeTcp));
        }
        if (mounted && generation == _xehnTestingGeneration) {
          setState(() => _xehnTestingDone += group.length);
        }
        if (classify && _xehnDiagnostics.quotaExceeded) break;
      }
    } on Object catch (error) {
      if (mounted && generation == _xehnTestingGeneration) {
        setState(
          () => _xehnPickError =
              '检测未完成：${userFacingError(_controller.strings, error)}',
        );
      }
    } finally {
      testingOwner.gateEditorOperations--;
      if (mounted && generation == _xehnTestingGeneration) {
        setState(() => _xehnTesting = false);
      }
    }
  }

  String _xehnTcpLabel(VpnGateServer server) {
    if (_xehnDiagnostics.freshRtt(server.id) case final ms?) {
      return 'WARP 路径实测 TCP ${ms}ms';
    }
    if (_xehnDiagnostics.tcpUnreachable.contains(server.id)) {
      return 'WARP 路径 TCP 不可达';
    }
    return server.tcpPort == null ? '未提供 TCP 测速端口' : '本机延迟未测';
  }

  String _xehnIpLabel(VpnGateServer server) =>
      switch (_xehnDiagnostics.ipClasses[server.ip]) {
        XehnIpClass.residential => 'XEHN 家宽候选 · ISP/ASN',
        XehnIpClass.datacenter => 'XEHN 机房 · ASN/ISP',
        _ => '网络类型未知',
      };

  void _settingsChanged() {
    if (_androidXehn &&
        mounted &&
        _foreground &&
        _directoryRevision != _controller.gateDirectoryRevision &&
        !_loading &&
        !_ownsRefresh &&
        !_saving &&
        !_xehnPicking &&
        !_xehnTesting &&
        _nodeOperation == null) {
      _directoryRevision = _controller.gateDirectoryRevision;
      unawaited(_load());
    }
    _observeXehnConnection();
    final settings = _stored;
    if (!mounted || _saving || settings == _baseline) return;
    setState(() {
      if (!_dirty) {
        _updateDraft(
          settings,
          _directory.savedServer?.matches(settings) == true
              ? _directory.savedServer
              : null,
        );
      }
      _baseline = settings;
    });
  }

  @override
  void didUpdateWidget(covariant VpnGateChainEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active) _visibilityChanged();
    if (oldWidget.controller == _controller) return;
    _xehnPickGeneration++;
    _xehnTestingGeneration++;
    _xehnPicking = false;
    _xehnTesting = false;
    _xehnLockedCountry = null;
    _clearXehnShortlist();
    _xehnDiagnostics.resetNetworkProbes();
    _abandonRefresh(oldWidget.controller);
    oldWidget.controller.removeListener(_settingsChanged);
    _controller.addListener(_settingsChanged);
    _baseline = _stored;
    _updateDraft(_baseline, null);
    unawaited(_load(refreshIfOld: true));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appResumed = state == AppLifecycleState.resumed;
    _visibilityChanged();
  }

  void _visibilityChanged() {
    _xehnPickGeneration++;
    _xehnTestingGeneration++;
    _xehnPicking = false;
    _xehnTesting = false;
    if (_androidXehn) {
      _xehnDiagnostics.resetNetworkProbes();
      _clearXehnShortlist();
      _xehnMobileProbeInfo = null;
    }
    _query++;
    _loading = false;
    if (_foreground) {
      unawaited(_load(refreshIfOld: true));
    } else if (_ownsRefresh) {
      unawaited(_cancelRefresh());
    }
    if (!_foreground && _nodeOperation != null) unawaited(_cancelNode());
  }

  @override
  void dispose() {
    _query++;
    WidgetsBinding.instance.removeObserver(this);
    _controller.removeListener(_settingsChanged);
    _hourly?.cancel();
    _poll?.cancel();
    _refreshWatchdog?.cancel();
    _ageTick?.cancel();
    _xehnPickGeneration++;
    _xehnTestingGeneration++;
    _xehnDiagnostics.dispose();
    if (_nodeOperation != null) unawaited(_cancelNode(rebuild: false));
    if (_scenePreparedDraft case final prepared?
        when widget.onRetainPreparedGate != null) {
      // The chain page retains this source's draft while another source is
      // shown. Its temporary configuration reference must survive with it.
      widget.onRetainPreparedGate!(prepared);
      _scenePreparedDraft = null;
    }
    unawaited(_releaseDraft());
    _abandonRefresh(_controller);
    super.dispose();
  }

  Future<void> _load({bool refreshIfOld = false}) async {
    if (!mounted || !_foreground) return;
    final query = ++_query;
    final refreshGeneration = _refreshGeneration;
    final startedDuringRefreshRequest = _refreshRequest != null;
    setState(() => _loading = true);
    try {
      final value = await _controller
          .listVpnGate(
            favoritesOnly: _favoritesOnly,
            countryCode: _country == 'ALL' || _country == 'UNKNOWN'
                ? null
                : _country,
            unknownCountry: _country == 'UNKNOWN',
            offset: _offset,
          )
          .timeout(const Duration(seconds: 8));
      if (!mounted ||
          !_foreground ||
          query != _query ||
          refreshGeneration != _refreshGeneration) {
        return;
      }
      if (_offset > 0 && _offset >= value.total) {
        _offset = 0;
        await _load(refreshIfOld: refreshIfOld);
        return;
      }
      setState(() {
        _directory = value;
        if (_androidXehn &&
            _ownsRefresh &&
            !value.refreshing &&
            !startedDuringRefreshRequest) {
          _controller.gateRefreshFinished(value.refreshStage == 'complete');
        }
        _fetchError = value.refreshStage == 'failed'
            ? xehnRefreshFailureBanner(
                genericError: _controller.strings.get('gate_fetch_error'),
                directory: value,
              )
            : (value.refreshStage == 'complete' ? null : _fetchError);
        if (!startedDuringRefreshRequest &&
            _refreshRequest == null &&
            const [
              'complete',
              'failed',
              'cancelled',
            ].contains(value.refreshStage)) {
          _ownsRefresh = false;
          _ignoreRefreshStage = true;
          _refreshWatchdog?.cancel();
        }
        if (_draftServer == null &&
            value.savedServer?.matches(_draft) == true) {
          _draftServer = value.savedServer;
        }
      });
      if (value.refreshing && !_ignoreRefreshStage) {
        _armRefreshWatchdog(_refreshGeneration);
      }
      if (refreshIfOld &&
          !_androidXehn &&
          !_refreshActive &&
          (value.fetchedAt == null ||
              DateTime.now().difference(value.fetchedAt!) >
                  const Duration(hours: 1))) {
        await _refresh();
      }
    } on Object {
      if (mounted && query == _query) {
        setState(
          () => _fetchError = _controller.strings.get('gate_fetch_error'),
        );
      }
      if (refreshIfOld &&
          !_androidXehn &&
          mounted &&
          query == _query &&
          !_refreshActive) {
        await _refresh();
      }
    } finally {
      if (mounted && query == _query) setState(() => _loading = false);
    }
  }

  Future<void> _pollRefresh() async {
    final query = _query;
    _pollingRefresh = true;
    try {
      // A directory query validates and sorts the entire pool before paging.
      // Status-only queries bypass that work and keep the visible rows intact.
      final value = await _controller
          .listVpnGate(statusOnly: true, limit: 1)
          .timeout(const Duration(seconds: 8));
      if (!mounted ||
          !_foreground ||
          query != _query ||
          _nodeOperation != null) {
        return;
      }
      if (!value.refreshing) {
        if (_androidXehn && _ownsRefresh) {
          _controller.gateRefreshFinished(value.refreshStage == 'complete');
        }
        // End the busy state BEFORE the independent cache read. A bad cache
        // must not keep the refresh indicator or all buttons disabled.
        _refreshWatchdog?.cancel();
        setState(() {
          _ownsRefresh = false;
          _ignoreRefreshStage = true;
          if (value.refreshStage == 'failed') {
            _fetchError = xehnRefreshFailureBanner(
              genericError: _controller.strings.get('gate_fetch_error'),
              directory: value,
            );
          }
        });
        await _load();
      }
    } on Object {
      if (mounted && _foreground && query == _query) {
        if (_androidXehn) {
          _failRefresh(_controller.strings.get('gate_fetch_error'));
        } else if (_fetchError == null) {
          setState(
            () => _fetchError = _controller.strings.get('gate_fetch_error'),
          );
        }
      }
    } finally {
      _pollingRefresh = false;
    }
  }

  Future<void> _refresh() async {
    if (!mounted ||
        _ownsRefresh ||
        _cancellingRefresh ||
        !_foreground ||
        _nodeOperation != null ||
        _saving ||
        _xehnPicking ||
        _xehnTesting) {
      return;
    }
    final generation = ++_refreshGeneration;
    _query++;
    final controller = _controller;
    setState(() {
      _loading = false;
      _ownsRefresh = true;
      _ignoreRefreshStage = false;
      _clearXehnShortlist();
      _xehnMobileProbeInfo = null;
      _xehnDiagnostics.resetNetworkProbes();
      _fetchError = null;
    });
    _armRefreshWatchdog(generation);
    final request = controller.refreshVpnGate().timeout(
      const Duration(seconds: 8),
    );
    _refreshRequest = request;
    try {
      await request;
    } on Object catch (error) {
      if (mounted && generation == _refreshGeneration) {
        if (_androidXehn) {
          _failRefresh(userFacingError(controller.strings, error));
        } else {
          setState(() {
            _ownsRefresh = false;
            _ignoreRefreshStage = true;
            _fetchError = userFacingError(controller.strings, error);
          });
        }
      }
    } finally {
      if (identical(_refreshRequest, request)) _refreshRequest = null;
    }
  }

  Future<void> _cancelRefresh() async {
    if (_cancellingRefresh) return;
    final generation = ++_refreshGeneration;
    _query++;
    final controller = _controller;
    final pending = _refreshRequest;
    _refreshWatchdog?.cancel();
    setState(() {
      _cancellingRefresh = true;
      _loading = false;
    });
    try {
      await _stopRefresh(controller, pending);
    } on Object {
      if (mounted && generation == _refreshGeneration) {
        setState(
          () => _fetchError = _controller.strings.get('gate_fetch_error'),
        );
      }
    }
    if (mounted && generation == _refreshGeneration) {
      setState(() {
        _ownsRefresh = false;
        _ignoreRefreshStage = true;
        _cancellingRefresh = false;
      });
      await _load();
    }
  }

  Future<void> _stopRefresh(
    AppController controller,
    Future<void>? pending,
  ) async {
    try {
      await pending?.timeout(const Duration(seconds: 2));
    } on Object {
      // A failed acknowledgement may still have started the native refresh.
    }
    await controller
        .refreshVpnGate(cancel: true)
        .timeout(const Duration(seconds: 5));
  }

  void _abandonRefresh(AppController controller) {
    _refreshGeneration++;
    _refreshWatchdog?.cancel();
    if (_ownsRefresh && !_cancellingRefresh) {
      unawaited(
        _stopRefresh(controller, _refreshRequest).catchError((Object _) {}),
      );
    }
    _ownsRefresh = false;
    _ignoreRefreshStage = true;
    _cancellingRefresh = false;
    _refreshRequest = null;
  }

  Future<void> _save() async {
    final owner = _controller;
    owner.gateEditorOperations++;
    try {
      await _saveSelection();
    } finally {
      owner.gateEditorOperations--;
    }
  }

  Future<void> _saveSelection() async {
    if (_saving || _accepted || _xehnPicking || _xehnTesting) return;
    setState(() {
      _saving = true;
      _saveError = null;
    });
    final target = _draft;
    // XEHN's country lock must be checked at the last user action as well as
    // when ranking. Changing the browse-country after picking must not
    // silently approve a foreign exit. The native engine pins an exact ID.
    final selectedCountry = _draftServer?.countryCode?.toUpperCase();
    final requiredCountry = XehnGatePolicy.validCountry(_country)
        ? _country
        : _xehnLockedCountry;
    if (_androidXehn &&
        target.enabled &&
        requiredCountry != null &&
        selectedCountry != requiredCountry) {
      setState(() {
        _saving = false;
        _xehnPickError = '当前节点与所选出口国家不一致，请重新选择该国节点。';
      });
      return;
    }
    final account = _controller.activeProfile.id;
    final intent = _controller.connectionIntent;
    if ((target.enabled || _sceneDraft && target.hasSelection) &&
        !await (_sceneDraft
            ? _prepareSceneSelection(target)
            : _runNode('prepare', target.serverId, target.configSha256))) {
      if (mounted) setState(() => _saving = false);
      return;
    }
    if (!mounted ||
        account != _controller.activeProfile.id ||
        intent != _controller.connectionIntent ||
        target != _draft) {
      if (mounted) setState(() => _saving = false);
      return;
    }
    final stored = _profile.vpnGate;
    final selected = _profile.copyWith(
      vpnGate: target.hasSelection
          ? target
          : stored.copyWith(enabled: target.enabled),
      chainExit: ChainExitSettings(
        enabled: target.enabled,
        source: ChainSource.vpnGate,
      ),
    );
    if (_sceneDraft) {
      setState(() {
        _saving = false;
        _accepted = true;
      });
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      // The parent scene now owns this prepared reference until it is saved or
      // discarded. Releasing it while popping this subpage could collect the
      // chosen configuration before the scene transaction retains it.
      final lease = _scenePreparedDraft ?? _borrowedReference(target);
      widget.onDraftGateLease?.call(lease);
      _scenePreparedDraft = null;
      widget.onDraftSelected!(selected);
      return;
    }
    final saved = await _controller.saveNetwork(
      selected,
      changedFields: ['vpn_gate', 'chain_exit'],
    );
    if (!mounted) return;
    setState(() {
      _saving = false;
      if (saved) {
        _baseline = _stored;
        if (_draft != _baseline) {
          _updateDraft(
            _baseline,
            _directory.savedServer?.matches(_baseline) == true
                ? _directory.savedServer
                : _draftServer,
          );
        }
      } else {
        _saveError =
            _controller.networkSettings.saveError == 'VPN_GATE_SELECTION_STALE'
            ? 'gate_select_again'
            : 'gate_save_error';
      }
    });
    if (saved) {
      unawaited(_releaseDraft());
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            _controller.networkSettingsMessage ??
                _controller.strings.get('settings_unknown'),
          ),
        ),
      );
    }
  }

  Future<void> _releaseDraft() async {
    final sceneLease = _scenePreparedDraft;
    _scenePreparedDraft = null;
    if (sceneLease != null) {
      await ScenarioGateLeases.of(_controller).release(sceneLease);
    }
    final selection = _preparedDraft;
    _preparedDraft = null;
    if (selection == null || _borrowed(selection)) return;
    try {
      await _controller.vpnGateNode(
        VpnGateNodeRequest(
          operationId: _controller.newVpnGateOperationId(),
          action: 'release',
          serverId: selection.serverId,
          configSha256: selection.configSha256,
        ),
      );
    } on Object {
      // Service startup also sweeps abandoned temporary references.
    }
  }

  Future<bool> _prepareSceneSelection(VpnGateSettings selection) async {
    final previous = _scenePreparedDraft;
    final borrowed = _borrowedReference(selection);
    final lease = await ScenarioGateLeases.of(_controller).ensure(
      selection,
      existing: previous?.matches(selection) == true ? previous : borrowed,
      isCurrent: () =>
          mounted &&
          _foreground &&
          selection.serverId == _draft.serverId &&
          selection.configSha256 == _draft.configSha256,
      prepare: (epoch) => _runNode(
        'prepare',
        selection.serverId,
        selection.configSha256,
        expectedSourceEpoch: epoch,
      ),
    );
    if (!mounted) {
      if (lease != null &&
          !identical(lease, borrowed) &&
          !identical(lease, previous)) {
        unawaited(ScenarioGateLeases.of(_controller).release(lease));
      }
      return false;
    }
    if (lease == null) {
      setState(() => _saveError = 'gate_prepare_error');
      return false;
    }
    _scenePreparedDraft = identical(lease, borrowed) ? null : lease;
    if (previous != null && !identical(previous, lease)) {
      unawaited(ScenarioGateLeases.of(_controller).release(previous));
    }
    return true;
  }

  Future<void> _cancelNode({bool rebuild = true}) async {
    final operation = _nodeOperation;
    final epoch = _nodeEpoch;
    _nodeOperation = null;
    _nodeEpoch = '';
    if (operation == null) return;
    if (mounted && rebuild) setState(() {});
    try {
      await _controller.vpnGateNode(
        VpnGateNodeRequest(
          operationId: operation,
          action: 'cancel',
          expectedSourceEpoch: epoch,
        ),
      );
    } on Object {
      /* A disconnected service cannot complete a UI apply. */
    }
  }

  Future<bool> _runNode(
    String action,
    String id,
    String hash, {
    String expectedHash = '',
    String expectedSourceEpoch = '',
  }) async {
    if (_nodeOperation != null) return false;
    final operation = _controller.newVpnGateOperationId();
    final account = _controller.activeProfile.id;
    final intent = _controller.connectionIntent;
    setState(() {
      _nodeOperation = operation;
      _nodeEpoch = expectedSourceEpoch;
      _nodeError = null;
      _saveError = null;
    });
    try {
      final preparationBudget = Stopwatch()..start();
      await _controller
          .vpnGateNode(
            VpnGateNodeRequest(
              operationId: operation,
              action: action,
              serverId: id,
              configSha256: hash,
              expectedFavoriteHash: expectedHash,
              expectedSourceEpoch: expectedSourceEpoch,
            ),
          )
          .timeout(const Duration(seconds: 8));
      while (mounted && _nodeOperation == operation && _foreground) {
        if (preparationBudget.elapsed >= const Duration(seconds: 20)) {
          throw TimeoutException('VPN Gate node preparation timed out');
        }
        if (account != _controller.activeProfile.id ||
            intent != _controller.connectionIntent) {
          await _cancelNode();
          return false;
        }
        final progress =
            (await _controller
                    .listVpnGate(limit: 1, statusOnly: true)
                    .timeout(const Duration(seconds: 5)))
                .nodeProgress;
        if (!mounted || _nodeOperation != operation) return false;
        if (progress.operationId != operation) {
          throw StateError('The node operation was replaced.');
        }
        if (progress.stage == 'complete') {
          if (action == 'prepare' && !_sceneDraft) {
            _preparedDraft = VpnGateSettings(serverId: id, configSha256: hash);
          }
          return true;
        }
        if (progress.stage == 'cancelled') return false;
        if (progress.stage == 'failed') {
          throw StateError(progress.error ?? 'Node preparation failed.');
        }
        await Future<void>.delayed(const Duration(milliseconds: 400));
      }
      return false;
    } on Object catch (error) {
      if (action == 'prepare' && _draftServer?.id == id) {
        unawaited(
          _xehnPreferences?.rememberFailure(id) ?? Future<void>.value(),
        );
      }
      if (mounted && _nodeOperation == operation) {
        setState(() {
          _saveError = 'gate_prepare_error';
          _nodeError = userFacingError(_controller.strings, error);
        });
      }
      await _cancelNode();
      return false;
    } finally {
      if (mounted && _nodeOperation == operation) {
        setState(() {
          _nodeOperation = null;
          _nodeEpoch = '';
        });
      }
      if (mounted) unawaited(_load());
    }
  }

  Future<void> _favorite(VpnGateServer server, {bool update = false}) async {
    final favorite = server.favorite;
    final selected = _draft.copyWith(enabled: false);
    if (favorite != null &&
        selected.serverId == server.id &&
        selected.configSha256 == favorite.configSha256 &&
        (_sceneDraft || !_borrowed(selected) && _preparedDraft != selected) &&
        _nodeOperation == null) {
      // Retain the user's exact local draft before its favorite is changed.
      if (!await (_sceneDraft
          ? _prepareSceneSelection(selected)
          : _runNode('prepare', server.id, favorite.configSha256))) {
        return;
      }
    }
    if (favorite != null && !update) {
      try {
        await _controller.vpnGateNode(
          VpnGateNodeRequest(
            operationId: _controller.newVpnGateOperationId(),
            action: 'remove_favorite',
            serverId: server.id,
            configSha256: favorite.configSha256,
            expectedFavoriteHash: favorite.configSha256,
          ),
        );
        if (mounted) await _load();
      } on Object {
        if (mounted) setState(() => _saveError = 'gate_prepare_error');
      }
      return;
    }
    await _runNode(
      update ? 'update_favorite' : 'favorite',
      server.id,
      update ? favorite!.latestConfigSha256! : server.configSha256,
      expectedHash: favorite?.configSha256 ?? '',
    );
  }

  @override
  Widget build(BuildContext context) => ControllerSelector<_GateView>(
    controller: _controller,
    active: (_) => _foreground,
    // Throughput and network-quality samples do not change this page.
    selector: (controller) => (
      catalogId: controller.strings.catalogId,
      phase: controller.snapshot.phase,
      gate: controller.snapshot.vpnGate,
      exit: controller.snapshot.exit,
      chain: controller.snapshot.chainExit,
      tcpSupported: controller.engineCapabilities?.vpnGateTcp ?? false,
      favoritesSupported:
          controller.engineCapabilities?.vpnGatePoolFavorites ?? false,
      networkMessage: controller.networkSettingsMessage,
      refreshingNetworkSettings: controller.networkSettings.refreshing,
    ),
    builder: (context, _) {
      final strings = _controller.strings;
      final snapshot = _controller.snapshot;
      final refreshing = _refreshActive;
      final supported =
          (_controller.engineCapabilities?.vpnGateTcp ?? false) &&
          (_controller.engineCapabilities?.vpnGatePoolFavorites ?? false);
      final onEnabledChanged = _saving || !supported
          ? null
          : (bool enabled) => setState(
              () =>
                  _updateDraft(_draft.copyWith(enabled: enabled), _draftServer),
            );
      final statusLabel = _sceneDraft
          ? null
          : !_dirty ||
                _controller.networkSettings.unconfirmed ||
                _controller.networkSettings.saveError != null
          ? _controller.networkSettingsMessage
          : null;
      // With nothing to apply or report, the bar would only hold a disabled
      // button, so it appears with the first edit, save or status instead.
      final showBar =
          _sceneDraft ||
          _dirty ||
          _saving ||
          _nodeOperation != null ||
          _nodeError != null ||
          _saveError != null ||
          statusLabel != null ||
          _controller.networkSettings.canRefresh;
      final bottomBar = VpnGateSelectionBar(
        strings: strings,
        onRefresh: !_sceneDraft && _controller.networkSettings.canRefresh
            ? () => _controller.networkSettings.refresh(requireRuntime: true)
            : null,
        refreshing: _controller.networkSettings.refreshing,
        statusLabel: statusLabel,
        draft: _draft,
        savedEnabled: _baseline.enabled,
        dirty: _sceneDraft || _dirty,
        connected: snapshot.isConnected,
        saving: _saving,
        preparing: _nodeOperation != null,
        server: _draftServer,
        saveError: _saveError,
        nodeError: _nodeError,
        saveLabel: _sceneDraft ? strings.get('scenario_choose_exit') : null,
        onCancel: _cancelNode,
        onApply:
            _saving ||
                _xehnPicking ||
                _xehnTesting ||
                _nodeOperation != null ||
                !_sceneDraft && !_dirty ||
                !_sceneDraft && snapshot.isTransitional ||
                _draft.enabled && (!_draft.hasSelection || !supported)
            ? null
            : _save,
      );
      final onRefresh =
          _nodeOperation != null ||
              _cancellingRefresh ||
              _xehnPicking ||
              _xehnTesting
          ? null
          : refreshing
          ? _cancelRefresh
          : _refresh;
      final now = widget.now();
      final fetchedAt = _directory.sourceFetchedAt;
      final age = fetchedAt == null ? null : now.difference(fetchedAt);
      final theme = Theme.of(context);
      final slivers = <Widget>[
        SliverToBoxAdapter(
          child: FocusTraversalGroup(
            child: ContentSection(
              key: const ValueKey('chain-gate-directory'),
              title: strings.get('gate_servers'),
              gap: 12,
              subtitle: _androidXehn
                  ? 'VPN Gate 官方实时查询；刷新失败保留旧缓存，不自动下载镜像。目录延迟不参与实测优选。'
                  : '${strings.get('gate_source_metrics')} ${strings.get('gate_tcp_scope')}',
              // Refresh belongs to the list it updates, beside its heading.
              trailing: TextButton.icon(
                key: const ValueKey('vpn-gate-refresh'),
                onPressed: onRefresh,
                icon: Icon(
                  refreshing ? LucideIcons.x : LucideIcons.refreshCw,
                  size: 18,
                ),
                label: Text(
                  strings.get(refreshing ? 'cancel' : 'gate_refresh'),
                ),
              ),
              children: [
                Text(
                  key: const ValueKey('vpn-gate-list-age'),
                  '${strings.get('gate_source_fetched')}: ${vpnGateObservationAge(fetchedAt, now, strings)}',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                if (_androidXehn && _directory.fetchedAt != null)
                  Text(
                    _directory.sourceUrl ==
                            'https://www.vpngate.net/api/iphone/'
                        ? '官方 API 查询时间（非服务器上线时间）：${_time(_directory.fetchedAt)}${_directory.cached ? ' · 旧缓存' : ''}'
                        : '旧镜像缓存（非实时官方列表）',
                  ),
                if (_androidXehn &&
                    snapshot.vpnGate.connected &&
                    snapshot.vpnGate.server != null)
                  Text(
                    snapshot.exit.countryCode == null ||
                            snapshot.exit.ipv4 == null
                        ? 'OpenVPN 已握手；最终出口仍待验证。'
                        : snapshot.exit.countryCode?.toUpperCase() ==
                              snapshot.vpnGate.server?.countryCode
                                  ?.toUpperCase()
                        ? '实际出口：${snapshot.exit.ipv4} · ${snapshot.exit.countryCode}（国家匹配）'
                        : '警告：实际出口国家与所选节点不一致，请断开并换节点。',
                    style: theme.textTheme.bodySmall,
                  ),
                if (_androidXehn && _directory.diagnostics.isNotEmpty)
                  ExpansionTile(
                    // M6-R5: must be a PageStorageKey. A keyless tile reads
                    // its expansion state under the ancestor PageStorageKeys
                    // — the same identifier the editor page's scroll view
                    // saves its scroll offset (a double) under — and
                    // _ExpansibleState.initState casts it as bool, throwing
                    // "type 'double' is not a subtype of type 'bool?'".
                    key: const PageStorageKey<String>(
                      'chain-gate-directory-diagnostics',
                    ),
                    title: const Text('目录请求诊断'),
                    children: [
                      for (final line in _directory.diagnostics.take(32))
                        Padding(
                          padding: const EdgeInsets.all(4),
                          child: Text(line),
                        ),
                    ],
                  ),
                if (age != null && age > const Duration(hours: 3))
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: InlineStatus(
                      label: strings.get(
                        age > const Duration(hours: 24)
                            ? 'gate_source_very_old'
                            : 'gate_source_old',
                      ),
                      tone: StatusTone.warning,
                    ),
                  ),
                const SizedBox(height: 16),
                if (_fetchError != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 16),
                    child: WarningBanner(
                      title: strings.get('error_generic'),
                      message: _fetchError!,
                      danger: true,
                    ),
                  ),
                VpnGateFilters(
                  strings: strings,
                  favoritesOnly: _favoritesOnly,
                  favoriteCount: _directory.favoriteCount,
                  country: _country,
                  countries: _directory.countries,
                  onScopeChanged: (favorites) {
                    if (_saving || _nodeOperation != null) return;
                    setState(() {
                      _favoritesOnly = favorites;
                      _country = _androidXehn ? _country : 'ALL';
                      _offset = 0;
                      _xehnPickGeneration++;
                      _xehnTestingGeneration++;
                      _xehnPicking = false;
                      _xehnTesting = false;
                      _xehnMobileProbeInfo = null;
                      _clearXehnShortlist();
                      _xehnDiagnostics.resetNetworkProbes();
                    });
                    unawaited(_load());
                  },
                  onCountryChanged: _saving
                      ? null
                      : (country) {
                          setState(() {
                            _country = country;
                            _offset = 0;
                            _xehnPickGeneration++;
                            _xehnPicking = false;
                            _xehnPickError = null;
                            _xehnMobileProbeInfo = null;
                            _clearXehnShortlist();
                            _xehnTestingGeneration++;
                            _xehnTesting = false;
                            _xehnDiagnostics.resetNetworkProbes();
                          });
                          unawaited(
                            _xehnPreferences?.setCountry(country) ??
                                Future<void>.value(),
                          );
                          unawaited(_load());
                        },
                ),
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 12,
                        runSpacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          if (_androidXehn)
                            FilledButton.icon(
                              key: const ValueKey('xehn-gate-auto-pick'),
                              onPressed:
                                  _xehnPicking ||
                                      _xehnTesting ||
                                      _loading ||
                                      refreshing ||
                                      _saving ||
                                      _nodeOperation != null ||
                                      !XehnGatePolicy.validCountry(_country)
                                  ? null
                                  : () => unawaited(_xehnAutoPick()),
                              icon: const Icon(LucideIcons.zap, size: 18),
                              label: Text(_xehnPicking ? '本机实测中…' : '一键实测优选'),
                            ),
                          if (_androidXehn && !_sceneDraft)
                            OutlinedButton.icon(
                              key: const ValueKey('xehn-gate-pick-and-apply'),
                              onPressed:
                                  _xehnPicking ||
                                      _xehnTesting ||
                                      _loading ||
                                      refreshing ||
                                      _saving ||
                                      _nodeOperation != null ||
                                      !XehnGatePolicy.validCountry(_country) ||
                                      !_controller.snapshot.isConnected
                                  ? null
                                  : () => unawaited(_xehnAutoPick(apply: true)),
                              icon: const Icon(LucideIcons.zap, size: 16),
                              label: const Text('优选并应用'),
                            ),
                          if (_androidXehn)
                            OutlinedButton.icon(
                              key: const ValueKey('xehn-gate-latency-test'),
                              onPressed:
                                  _xehnTesting ||
                                      _xehnPicking ||
                                      _loading ||
                                      refreshing ||
                                      _saving
                                  ? null
                                  : () => unawaited(
                                      _xehnTestBatch(classify: false),
                                    ),
                              icon: const Icon(LucideIcons.timer, size: 16),
                              label: const Text('延迟测试'),
                            ),
                          if (_androidXehn)
                            OutlinedButton.icon(
                              key: const ValueKey('xehn-gate-isp-check'),
                              onPressed:
                                  _xehnTesting ||
                                      _xehnPicking ||
                                      _loading ||
                                      refreshing ||
                                      _saving ||
                                      _xehnDiagnostics.quotaExceeded
                                  ? null
                                  : () => unawaited(
                                      _xehnTestBatch(classify: true),
                                    ),
                              icon: const Icon(LucideIcons.house, size: 16),
                              label: const Text('识别家宽'),
                            ),
                          Text(
                            _androidXehn
                                ? '默认日本 · 目录最多 1000 条 · 同地区最多抽测 3 批，每批 20 条 · 优选保留最多 16 条'
                                : '先筛国家 · 最多 200 条 · 家宽候选优先 · 应用后生效',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                      if (_androidXehn && _xehnTesting)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Text(
                            '检测中 $_xehnTestingDone / $_xehnTestingTotal（每次最多12条）',
                          ),
                        ),
                      if (_androidXehn && _xehnDiagnostics.quotaExceeded)
                        const Padding(
                          padding: EdgeInsets.only(top: 8),
                          child: Text('ISP 查询已到达服务端配额，今天不再重复请求。'),
                        ),
                      if (_androidXehn)
                        Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: Text(
                            '先连接 WARP，再经真实 WARP 路径 8 并发 / 3 秒 TCP 探测（2 分钟有效）；TCP 可达不等于 OpenVPN 握手成功。家宽仅表示候选。',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      if (_androidXehn && _xehnMobileProbeInfo != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Text(_xehnMobileProbeInfo!),
                        ),
                      if (_androidXehn && _xehnShortlist != null)
                        TextButton(
                          onPressed: _xehnPicking || _xehnTesting || _saving
                              ? null
                              : () => setState(
                                  () => _xehnShowAll = !_xehnShowAll,
                                ),
                          child: Text(_xehnShowAll ? '返回实测优选列表' : '查看完整候选目录'),
                        ),
                      if (_xehnPickError != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Text(
                            _xehnPickError!,
                            style: TextStyle(color: theme.colorScheme.error),
                          ),
                        ),
                    ],
                  ),
                ),
                if (_loading || refreshing || _xehnPicking || _xehnTesting)
                  const LinearProgressIndicator(minHeight: 2),
                if (_showXehnShortlist &&
                    _visibleServers.isEmpty &&
                    !_xehnPicking)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 24),
                    child: Text('本轮没有实测可达节点。'),
                  ),
                if (!_showXehnShortlist &&
                    _directory.servers.isEmpty &&
                    !_loading)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 24),
                    child: Text(
                      strings.get(
                        _favoritesOnly ? 'gate_favorites_empty' : 'gate_empty',
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
        SliverList.builder(
          itemCount: _visibleServers.length,
          findChildIndexCallback: (key) {
            if (key is! ValueKey<(String, String)>) return null;
            final index = _visibleServers.indexWhere(
              (server) => (server.id, server.configSha256) == key.value,
            );
            return index < 0 ? null : index;
          },
          itemBuilder: (context, index) =>
              _serverRow(_visibleServers[index], strings),
        ),
        SliverToBoxAdapter(
          child: PanelStack(
            spacing: 28,
            children: [
              if (!_showXehnShortlist)
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      strings
                          .get('gate_paging')
                          .replaceAll(
                            '{current}',
                            '${_visibleTotal == 0 ? 0 : _offset + 1}–${_offset + _directory.servers.length}',
                          )
                          .replaceAll('{total}', '$_visibleTotal'),
                    ),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          tooltip: strings.get('gate_previous'),
                          onPressed: _offset == 0 || _loading
                              ? null
                              : () {
                                  setState(
                                    () => _offset = (_offset - 50).clamp(
                                      0,
                                      _directory.total,
                                    ),
                                  );
                                  unawaited(_load());
                                },
                          icon: const Icon(LucideIcons.chevronLeft),
                        ),
                        IconButton(
                          tooltip: strings.get('gate_next'),
                          onPressed:
                              _offset + _directory.servers.length >=
                                      _visibleTotal ||
                                  _loading
                              ? null
                              : () {
                                  setState(() => _offset += 50);
                                  unawaited(_load());
                                },
                          icon: const Icon(LucideIcons.chevronRight),
                        ),
                      ],
                    ),
                  ],
                ),
              // Provenance and licensing stay one tap away instead of
              // trailing the list as a second section.
              ContentSection(
                children: [
                  ExpansionTile(
                    key: const PageStorageKey<String>(
                      'vpn-gate-source-details',
                    ),
                    tilePadding: EdgeInsets.zero,
                    title: Text(strings.get('gate_directory')),
                    expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
                    childrenPadding: const EdgeInsets.only(bottom: 12),
                    children: [
                      Text(
                        '${strings.get('gate_source_fetched')}: ${_time(_directory.sourceFetchedAt)}',
                      ),
                      Text(
                        '${strings.get('gate_received')}: ${_directory.fetchedAt?.toLocal().toString().split('.').first ?? '—'}',
                      ),
                      PageStorage(
                        bucket: _directoryTextStorage,
                        child: SelectableText(
                          '${strings.get('gate_source')}: ${_directory.sourceUrl ?? '—'}',
                        ),
                      ),
                      Text(
                        strings.get(
                          _directory.fetchedAt == null
                              ? 'gate_no_cache'
                              : _directory.cached
                              ? 'gate_cached'
                              : 'gate_verified',
                        ),
                      ),
                      Text(strings.get('gate_freshness')),
                      Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: TextButton(
                          onPressed: () => showLicensePage(
                            context: context,
                            applicationName: 'Usque',
                          ),
                          child: Text(
                            MaterialLocalizations.of(context).licensesPageTitle,
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (_directory.failures.isNotEmpty)
                    ExpansionTile(
                      key: const PageStorageKey<String>(
                        'vpn-gate-directory-failures',
                      ),
                      title: Text(strings.get('gate_fetch_error')),
                      children: [
                        for (final failure in _directory.failures)
                          Padding(
                            padding: const EdgeInsets.all(8),
                            child: PageStorage(
                              bucket: _directoryTextStorage,
                              child: SelectableText(failure),
                            ),
                          ),
                      ],
                    ),
                ],
              ),
            ],
          ),
        ),
      ];
      final page = widget.chainPageBuilder(
        enabled: _draft.enabled,
        onEnabledChanged: onEnabledChanged,
        bottomBar: showBar ? bottomBar : null,
        warning: !supported
            ? WarningBanner(
                title: strings.get('error_generic'),
                message: strings.vpnGateUnsupported,
              )
            : null,
        slivers: slivers,
      );
      final refreshable = PageShortcut(
        activator: const SingleActivator(LogicalKeyboardKey.f5),
        onInvoke: _nodeOperation != null || _cancellingRefresh || refreshing
            ? null
            : () => unawaited(_refresh()),
        child: page,
      );
      return UnsavedChangesGuard(
        key: widget.leaveGuardKey,
        strings: strings,
        dirty: !_accepted && (_dirty || widget.otherPending),
        saving: _saving,
        child: RadioGroup<(String, String)>(
          groupValue: (_draft.serverId, _draft.configSha256),
          onChanged: (value) {
            if (value == null ||
                _saving ||
                _xehnPicking ||
                _xehnTesting ||
                _nodeOperation != null) {
              return;
            }
            final server = _visibleServers
                .where((server) => (server.id, server.configSha256) == value)
                .firstOrNull;
            if (server != null) _selectServer(server);
          },
          child: refreshable,
        ),
      );
    },
  );
  Widget _serverRow(VpnGateServer server, AppStrings strings) {
    final selected = server.matches(_draft);
    final enabled =
        !_saving && !_xehnPicking && !_xehnTesting && _nodeOperation == null;
    final supported =
        _controller.engineCapabilities?.vpnGatePoolFavorites ?? false;
    final favorite = server.favorite;
    return Column(
      key: ValueKey((server.id, server.configSha256)),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        VpnGateServerRow(
          showHistoricalMetrics: !_androidXehn,
          server: server,
          strings: strings,
          now: widget.now(),
          selected: selected,
          chainLayout: true,
          saved:
              _profile.chainSource == ChainSource.vpnGate &&
              _baseline.enabled &&
              server.matches(_baseline),
          current:
              _controller.snapshot.isConnected &&
              _controller.snapshot.chainExit.currentProfile == null &&
              _controller.snapshot.vpnGate.connected &&
              _controller.snapshot.vpnGate.server?.id == server.id &&
              _controller.snapshot.vpnGate.server?.configSha256 ==
                  server.configSha256,
          onSelect: !enabled ? null : () => _selectServer(server),
          onFavorite:
              !supported ||
                  (favorite == null && (_saving || _nodeOperation != null))
              ? null
              : () => _favorite(server),
          onUpdateFavorite: !supported || _saving || _nodeOperation != null
              ? null
              : () => _favorite(server, update: true),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
          child: Wrap(
            spacing: 12,
            runSpacing: 5,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (_androidXehn) Text(_xehnTcpLabel(server)),
              if (_androidXehn) Text(_xehnIpLabel(server)),
              if (_androidXehn)
                XehnPrescreenScoreLabel(
                  ffraudScore: _xehnFfraudScores[server.ip],
                  ipureLevel: _xehnIpureLevels[server.ip],
                  shortlistShowing: _showXehnShortlist,
                  prescreenRan: _xehnPrescreenReport?.ran ?? false,
                ),
              if (_androidXehn)
                if (_xehnDiagnostics.ispNames[server.ip] case final isp?
                    when isp.isNotEmpty)
                  Text(isp, maxLines: 1, overflow: TextOverflow.ellipsis),
            ],
          ),
        ),
      ],
    );
  }

  /// Choosing a node also turns the chain on in the draft; nothing changes
  /// until the draft is applied.
  void _selectServer(VpnGateServer server, {bool automatic = false}) {
    if (_androidXehn &&
        XehnGatePolicy.validCountry(_country) &&
        server.countryCode?.toUpperCase() != _country) {
      return;
    }
    if (!server.matches(_draft)) unawaited(_releaseDraft());
    setState(() {
      _updateDraft(
        _draft.copyWith(enabled: true, automatic: automatic, server: server),
        server,
      );
      _xehnLockedCountry = XehnGatePolicy.validCountry(_country)
          ? _country
          : null;
      _xehnPickError = null;
      _saveError = null;
      if (!_xehnPicking) _xehnMobileProbeInfo = null;
    });
  }

  String _time(DateTime? value) =>
      value?.toLocal().toString().split('.').first ?? '—';
}
