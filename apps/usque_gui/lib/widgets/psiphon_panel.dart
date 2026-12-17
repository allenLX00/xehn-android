import 'dart:async';

import 'package:flutter/material.dart';

import '../core/chain_strings.dart';
import '../core/country_strings.dart';
import '../models/app_models.dart';
import '../services/engine_client.dart';
import '../state/app_controller.dart';
import 'common.dart';

/// M6-R9 Psiphon exit panel: picks the egress region.
///
/// Regions come from the tunnel manager's cache (AvailableEgressRegions +
/// datastore scan after a first connect). Before any connect the panel shows
/// the 12-country fallback and labels it as a fallback — never as the
/// complete list. Missing data is "unknown", never an invented region.
/// The ExpansionTile keeps a [PageStorageKey] so its open state survives
/// list rebuilds (a ValueKey would collapse it on every rebuild).
class PsiphonPanel extends StatefulWidget {
  const PsiphonPanel({
    required this.controller,
    required this.selectedRegionId,
    required this.onSelectRegion,
    required this.selectionEnabled,
    super.key,
  });

  final AppController controller;

  /// Null = never set; empty = Automatic (fastest).
  final String? selectedRegionId;
  final ValueChanged<String> onSelectRegion;
  final bool selectionEnabled;

  @override
  State<PsiphonPanel> createState() => PsiphonPanelState();
}

class PsiphonPanelState extends State<PsiphonPanel> {
  PsiphonRegions? _regions;
  Timer? _retryTimer;

  AppController get _app => widget.controller;

  /// The tunnel is running a Psiphon exit right now, so a region list that
  /// has not been discovered yet is still being discovered.
  bool get _discovering {
    if (_regions?.discovered == true) return false;
    final chain = _app.activeProfile.chainExit;
    return _app.snapshot.isConnected &&
        chain?.enabled == true &&
        chain?.source == ChainSource.psiphonVpn;
  }

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final regions = await _app.psiphonRegions();
    if (!mounted) return;
    setState(() => _regions = regions);
    // A live Psiphon tunnel discovers regions shortly after connecting;
    // one bounded re-read lets the fallback give way to the real list
    // without polling forever.
    if (!regions.discovered && _discovering) {
      _retryTimer?.cancel();
      _retryTimer = Timer(const Duration(seconds: 8), () {
        if (mounted) unawaited(_load());
      });
    }
  }

  String _regionLabel(String code) =>
      _app.strings.countryName(code, fallback: code);

  String get _selectionLabel {
    final selected = widget.selectedRegionId;
    if (selected == null || selected.isEmpty) {
      return _app.strings.chain('psiphon_automatic');
    }
    return _regionLabel(selected);
  }

  @override
  Widget build(BuildContext context) {
    final strings = _app.strings;
    final regions = _regions;
    final theme = Theme.of(context);
    return ExpansionTile(
      key: const PageStorageKey<String>('psiphon-panel'),
      // Brand name, not a translated string: it is identical in every
      // locale, so it stays out of the translation tables (which require
      // every non-English value to differ from English).
      title: Text(ChainSource.psiphonVpn.label),
      subtitle: Text(
        _selectionLabel,
        style: theme.textTheme.bodySmall?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
      childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      children: [
        if (regions == null)
          const LinearProgressIndicator(minHeight: 2)
        else ...[
          DropdownButtonFormField<String>(
            key: ValueKey(
              'psiphon-region-${widget.selectedRegionId ?? ''}',
            ),
            initialValue: widget.selectedRegionId ?? '',
            isExpanded: true,
            style: FieldDropdown.valueStyle(context),
            iconSize: FieldDropdown.iconSize,
            decoration: FieldDropdown.decoration(context),
            items: [
              DropdownMenuItem(
                value: '',
                child: Text(strings.chain('psiphon_automatic')),
              ),
              for (final code in regions.regions)
                DropdownMenuItem(
                  value: code,
                  child: Text(_regionLabel(code)),
                ),
              // A saved region the list no longer offers (stale cache):
              // keep it selectable instead of silently dropping the pick.
              if ((widget.selectedRegionId ?? '').isNotEmpty &&
                  !regions.regions.contains(widget.selectedRegionId))
                DropdownMenuItem(
                  value: widget.selectedRegionId!,
                  child: Text(_regionLabel(widget.selectedRegionId!)),
                ),
            ],
            onChanged: widget.selectionEnabled
                ? (value) {
                    if (value != null) widget.onSelectRegion(value);
                  }
                : null,
          ),
          const SizedBox(height: 8),
          Text(
            regions.discovered
                ? strings
                      .chain('psiphon_regions_count')
                      .replaceAll('{count}', '${regions.regions.length}')
                : _discovering
                ? strings.chain('psiphon_discovering')
                : strings.chain('psiphon_fallback'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ],
    );
  }
}
