import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:usque/models/app_models.dart';
import 'package:usque/services/control_codec.dart';
import 'package:usque/services/engine_client.dart';
import 'package:usque/state/app_controller.dart';
import 'package:usque/widgets/chain_source_picker.dart';
import 'package:usque/widgets/psiphon_panel.dart';

import 'audit_forms_test.dart' show decode;
import 'ui_workflow_test.dart' show workflowHost;
import 'vpngate_test.dart' show GateEngine;

void main() {
  group('Psiphon chain exit model', () {
    test('psiphon source wires as psiphon_vpn', () {
      expect(ChainSource.psiphonVpn.wire, 'psiphon_vpn');
      expect(ChainSource.psiphonVpn.label, 'Psiphon');
      expect(ChainSource.parse('psiphon_vpn'), ChainSource.psiphonVpn);
      expect(ChainSource.psiphonVpn.isProxy, isFalse);
      expect(ChainSource.psiphonVpn.isWireguard, isFalse);
    });

    test('region id round-trips through maps, including empty automatic', () {
      for (final region in ['JP', '']) {
        final settings = ChainExitSettings(
          enabled: true,
          source: ChainSource.psiphonVpn,
          psiphonRegionId: region,
        );
        final mapped = ChainExitSettings.fromMap(settings.toMap());
        expect(mapped, settings);
        expect(mapped.psiphonRegionId, region);
        expect(mapped.toMap()['psiphon_region_id'], region);
      }
      final unset = ChainExitSettings.fromMap(const {
        'enabled': true,
        'source': 'psiphon_vpn',
      });
      expect(unset.psiphonRegionId, isNull);
      expect(unset.toMap().containsKey('psiphon_region_id'), isFalse);
    });

    test('copyWith keeps or clears the region', () {
      const settings = ChainExitSettings(
        enabled: true,
        source: ChainSource.psiphonVpn,
        psiphonRegionId: 'JP',
      );
      expect(settings.copyWith().psiphonRegionId, 'JP');
      expect(
        settings.copyWith(psiphonRegionId: 'DE').psiphonRegionId,
        'DE',
      );
      expect(
        settings.copyWith(clearPsiphonRegion: true).psiphonRegionId,
        isNull,
      );
      expect(settings.copyWith(clearSelection: true).psiphonRegionId, isNull);
    });

    test('region survives the protobuf round trip, including empty automatic', () {
      for (final region in ['JP', '']) {
        final original = UsqueProfile.defaultProfile().copyWith(
          chainExit: ChainExitSettings(
            enabled: true,
            source: ChainSource.psiphonVpn,
            psiphonRegionId: region,
          ),
        );
        final decoded = decode(const ControlCodec().encodeProfile(original));
        expect(decoded.chainExit?.source, ChainSource.psiphonVpn);
        expect(decoded.chainExit?.psiphonRegionId, region);
        expect(decoded.chainExit?.enabled, isTrue);
      }
    });

    test('picker offers Psiphon only with the native capability', () {
      expect(
        ChainSourcePicker.available(null, ChainSource.psiphonVpn),
        isFalse,
      );
      expect(
        ChainSourcePicker.available(
          const EngineCapabilities(),
          ChainSource.psiphonVpn,
        ),
        isFalse,
      );
      expect(
        ChainSourcePicker.available(
          const EngineCapabilities(chainPsiphon: true),
          ChainSource.psiphonVpn,
        ),
        isTrue,
      );
      expect(
        ChainSourcePicker.groups
            .expand((group) => group.$2)
            .contains(ChainSource.psiphonVpn),
        isTrue,
      );
    });

    test('capabilities carry chain_psiphon', () {
      expect(
        const EngineCapabilities(chainPsiphon: true).chainPsiphon,
        isTrue,
      );
      expect(
        EngineCapabilities.fromMap(const {'chain_psiphon': true}).chainPsiphon,
        isTrue,
      );
      expect(
        EngineCapabilities.fromMap(const {'chain_psiphon': 'true'}).chainPsiphon,
        isFalse,
      );
      expect(
        const EngineCapabilities(chainPsiphon: true),
        isNot(const EngineCapabilities()),
      );
    });

    test('exit snapshot carries the measured speed', () {
      const exit = ExitInfo(measuredBps: 90000, speedSlow: true);
      expect(exit.measuredBps, 90000);
      expect(exit.speedSlow, isTrue);
      expect(const ExitInfo().measuredBps, isNull);
      expect(const ExitInfo().speedSlow, isFalse);
    });
  });

  group('Psiphon regions', () {
    test('fromMap keeps only valid codes and the discovery flag', () {
      final discovered = PsiphonRegions.fromMap(const {
        'regions': ['JP', 'us', 'ZZZ', 12, ''],
        'discovered': true,
      });
      expect(discovered.regions, ['JP', 'US']);
      expect(discovered.discovered, isTrue);
      final undiscovered = PsiphonRegions.fromMap(const {
        'regions': ['JP'],
        'discovered': false,
      });
      expect(undiscovered.discovered, isFalse);
      final empty = PsiphonRegions.fromMap(const {'regions': []});
      expect(empty.regions, isEmpty);
      expect(empty.discovered, isFalse);
    });

    test('fallback is the 12-country set and is not discovered', () {
      final fallback = PsiphonRegions.fallback();
      expect(fallback.regions, hasLength(12));
      expect(
        fallback.regions,
        containsAll(['US', 'GB', 'DE', 'FR', 'NL', 'CA', 'JP', 'KR', 'SG', 'HK', 'IN', 'AU']),
      );
      expect(fallback.discovered, isFalse);
    });
  });

  group('Psiphon slow-restart budget', () {
    test('restarts once per session and only for a slow Psiphon exit', () {
      bool decision({
        bool connected = true,
        bool psiphonExit = true,
        bool speedSlow = true,
        int restarts = 0,
      }) => shouldRestartSlowPsiphon(
        connected: connected,
        psiphonExit: psiphonExit,
        speedSlow: speedSlow,
        restartsThisSession: restarts,
      );
      expect(decision(), isTrue);
      expect(decision(restarts: 1), isFalse);
      expect(decision(connected: false), isFalse);
      expect(decision(psiphonExit: false), isFalse);
      expect(decision(speedSlow: false), isFalse);
    });
  });

  group('PsiphonPanel', () {
    late PsiphonTestEngine engine;
    late AppController app;
    String? selected;

    Future<void> pumpPanel(
      WidgetTester tester, {
      PsiphonRegions? regions,
      String? selectedRegion,
    }) async {
      SharedPreferences.setMockInitialValues({});
      engine = PsiphonTestEngine();
      if (regions != null) engine.regions = regions;
      app = AppController(engine);
      await app.initialize();
      app.localePreference = LocalePreference.english;
      addTearDown(app.dispose);
      selected = selectedRegion;
      await tester.pumpWidget(
        workflowHost(
          app,
          home: Scaffold(
            body: PsiphonPanel(
              controller: app,
              selectedRegionId: selected,
              onSelectRegion: (region) => selected = region,
              selectionEnabled: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    Future<void> expandPanel(WidgetTester tester) async {
      await tester.tap(find.text('Psiphon'));
      await tester.pumpAndSettle();
    }

    testWidgets('fallback list is labeled as a fallback, never complete', (
      tester,
    ) async {
      await pumpPanel(tester);
      await expandPanel(tester);
      expect(
        find.text(
          'Fallback list — the full list appears after the first connection.',
        ),
        findsOneWidget,
      );
      expect(find.text('Automatic (fastest)'), findsWidgets);
      // The ExpansionTile keeps a PageStorageKey, never a ValueKey.
      expect(
        find.byKey(const PageStorageKey<String>('psiphon-panel')),
        findsOneWidget,
      );
    });

    testWidgets('discovered list shows its count and real country names', (
      tester,
    ) async {
      await pumpPanel(
        tester,
        regions: const PsiphonRegions(
          regions: ['JP', 'US'],
          discovered: true,
        ),
      );
      await expandPanel(tester);
      expect(find.text('2 regions available'), findsOneWidget);
      expect(
        find.text(
          'Fallback list — the full list appears after the first connection.',
        ),
        findsNothing,
      );
      await tester.tap(find.byType(DropdownButtonFormField<String>));
      await tester.pumpAndSettle();
      expect(find.text('Japan'), findsOneWidget);
      expect(find.text('United States'), findsOneWidget);
      await tester.tap(find.text('Japan'));
      await tester.pumpAndSettle();
      expect(selected, 'JP');
    });

    testWidgets('automatic is always present and selectable', (tester) async {
      await pumpPanel(
        tester,
        regions: const PsiphonRegions(
          regions: ['JP'],
          discovered: true,
        ),
        selectedRegion: 'JP',
      );
      await expandPanel(tester);
      await tester.tap(find.byType(DropdownButtonFormField<String>));
      await tester.pumpAndSettle();
      expect(find.text('Automatic (fastest)'), findsWidgets);
      await tester.tap(find.text('Automatic (fastest)').last);
      await tester.pumpAndSettle();
      expect(selected, '');
    });

    testWidgets('a stale saved region stays selectable', (tester) async {
      await pumpPanel(
        tester,
        regions: const PsiphonRegions(
          regions: ['JP', 'US'],
          discovered: true,
        ),
        selectedRegion: 'ZZ',
      );
      await expandPanel(tester);
      // Unknown data is shown as the code itself, never a guessed name:
      // once in the tile subtitle, once as the dropdown value.
      expect(find.text('ZZ'), findsWidgets);
    });
  });
}

class PsiphonTestEngine extends GateEngine implements PsiphonClient {
  PsiphonRegions regions = PsiphonRegions.fallback();

  @override
  Future<PsiphonRegions> psiphonRegions() async => regions;
}
