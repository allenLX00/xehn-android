// M6-R7 BLOCKER-02 (GPTPLUS review P0 #3): PageStorage regression test.
//
// The snapshot used everywhere here is FULLY LEGAL booleans (no
// double-typed bools anywhere) — this isolates the PageStorage defect
// from the M6-R5 bool-coercion defect. Each page is scrolled for real
// (a double scroll offset is saved in the route's PageStorage bucket),
// the page subtree is destroyed and recreated, and the ExpansionTiles
// are expanded / collapsed / rebuilt / scroll-restored. On the unfixed
// tree the ads-rules tile reads the saved double offset as a bool in
// _ExpansibleState.initState and the page red-screens with
// "type 'double' is not a subtype of type 'bool?' in type cast".
//
// Mechanism (verified in the Flutter SDK source, page_storage.dart):
// readState/writeState with no explicit identifier compute the
// identifier from the PageStorageKeys found on the path from the widget
// to the owning PageStorage — a plain ValueKey is IGNORED. So a tile
// with a ValueKey inside a scroll view with a PageStorageKey shares
// the scroll offset's identifier, and the double offset and the bool
// expanded state collide in one bucket entry. A PageStorageKey on the
// tile gives it its own identifier. Each ModalRoute has its own bucket.
//
// The two dialog tiles (chain_proxy_form.dart:163, no key;
// chain_batch_import.dart:256-257, ValueKey per item) are NOT defects:
// UsqueDialog is an AlertDialog with a keyless SingleChildScrollView,
// there is no PageStorageKey'd scroll view anywhere in the dialog
// subtree, and the dialog is a separate route with its own bucket, so
// no persisted double offset exists for the tile to read. They are
// covered below with no-throw regression tests documenting that
// judgment — not fixed as defects.

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:usque/core/chain_strings.dart';
import 'package:usque/models/app_models.dart';
import 'package:usque/screens/chain_proxy_screen.dart';
import 'package:usque/screens/geo_direct_settings_screen.dart';
import 'package:usque/state/app_controller.dart';

import 'ads_rules_test.dart' show AdsEngine;
import 'chain_batch_import_test.dart' as batch;
import 'chain_proxy_test.dart' show ChainEngine, hostChain;
import 'm6r5_home_red_screen_test.dart' show M6R5HomeFixture, showM6R5Home;
import 'm6r5_snapshot_bool_coercion_test.dart' show deviceSnapshot;
import 'ui_workflow_test.dart' show workflowHost;
import 'vpngate_test.dart' as gate;

Finder _pageScrollable(WidgetTester tester) => find
    .descendant(
      of: find.byType(CustomScrollView).first,
      matching: find.byType(Scrollable),
    )
    .first;

double _pageScrollOffset(WidgetTester tester) {
  return tester.state<ScrollableState>(_pageScrollable(tester)).position.pixels;
}

Future<void> _scrollPage(WidgetTester tester) async {
  // Drag the page's own Scrollable (not the CustomScrollView widget —
  // a fling from its center can land on a child that wins the gesture).
  await tester.drag(_pageScrollable(tester), const Offset(0, -800));
  await tester.pumpAndSettle();
  // The scroll must really move: otherwise no double offset is saved
  // and the test would pass vacuously.
  expect(
    _pageScrollOffset(tester),
    greaterThan(0),
    reason: 'page did not scroll — no double offset saved',
  );
}

Future<void> _destroySubtree(WidgetTester tester, AppController app) async {
  await tester.pumpWidget(workflowHost(app, home: const SizedBox.shrink()));
  await tester.pumpAndSettle();
}

void _expectCleanPage(WidgetTester tester) {
  expect(tester.takeException(), isNull);
  expect(find.byType(ErrorWidget), findsNothing);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('M6-R7 BLOCKER-02: PageStorage double-as-bool (P0 #3)', () {
    testWidgets('ads rules details tile survives scroll + rebuild', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(720, 700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      // AppController.initialize() awaits SharedPreferences.getInstance();
      // without the mock the method channel never answers and initialize
      // hangs (this is what the ads-rules test's setUp provides).
      SharedPreferences.setMockInitialValues({
        'onboarding_complete': true,
        'update_checks_enabled': false,
      });
      final engine = AdsEngine();
      final app = AppController(engine);
      await app.initialize();
      addTearDown(app.dispose);
      await tester.pumpWidget(
        workflowHost(app, home: GeoDirectSettingsScreen(controller: app)),
      );
      await tester.pumpAndSettle();

      final details = find.text(app.strings.get('ads_details'));
      expect(details, findsOneWidget);
      await _scrollPage(tester);
      await _destroySubtree(tester, app);
      await tester.pumpWidget(
        workflowHost(app, home: GeoDirectSettingsScreen(controller: app)),
      );
      await tester.pumpAndSettle();
      _expectCleanPage(tester);

      // Expand, collapse, rebuild, scroll again — no type error at any
      // step, and the scroll offset restores.
      await tester.ensureVisible(details);
      await tester.pumpAndSettle();
      await tester.tap(details);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ads-update')), findsOneWidget);
      _expectCleanPage(tester);
      await tester.tap(details);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ads-update')), findsNothing);
      _expectCleanPage(tester);
      await _scrollPage(tester);
      _expectCleanPage(tester);
    });

    testWidgets(
      'home connection-details tile survives scroll + rebuild',
      (tester) async {
        final fixture = M6R5HomeFixture();
        // Fully legal booleans: the M6-R5 coercion defect is not in play.
        fixture.app.snapshot = EngineSnapshot.fromMap(deviceSnapshot());
        await showM6R5Home(tester, fixture);
        final details = find.text(fixture.app.strings.get('connection_details'));
        expect(details, findsOneWidget);
        await _scrollPage(tester);
        await _destroySubtree(tester, fixture.app);
        // Re-pump the same home WITHOUT calling showM6R5Home again:
        // it registers addTearDown(fixture.app.dispose), and a second
        // registration disposes the controller twice.
        await tester.pumpWidget(workflowHost(fixture.app));
        await tester.pumpAndSettle();
        _expectCleanPage(tester);
        await tester.ensureVisible(details);
        await tester.pumpAndSettle();
        await tester.tap(details);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('home-exit-purity')), findsOneWidget);
        expect(find.text('risk 3%'), findsOneWidget);
        _expectCleanPage(tester);
        await tester.tap(details);
        await tester.pumpAndSettle();
        _expectCleanPage(tester);
        await _scrollPage(tester);
        _expectCleanPage(tester);
      },
      // The home details tile only exists on Android (home_screen.dart).
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets('chain directory diagnostics tile survives scroll + rebuild', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final engine = gate.GateEngine()
        ..diagnostics = const [
          'WarpRaw: attempt 1: 15004 ms',
          'WarpRaw: attempt 2: 5003 ms',
        ];
      final app = await gate.host(tester, engine);
      final diagnosticsTile = find.text('目录请求诊断');
      expect(diagnosticsTile, findsOneWidget);
      await _scrollPage(tester);
      await _destroySubtree(tester, app);
      await tester.pumpWidget(
        workflowHost(app, home: ChainProxyScreen(controller: app)),
      );
      await tester.pumpAndSettle();
      _expectCleanPage(tester);
      await tester.ensureVisible(diagnosticsTile);
      await tester.pumpAndSettle();
      await tester.tap(diagnosticsTile);
      await tester.pumpAndSettle();
      expect(find.textContaining('15004 ms'), findsOneWidget);
      _expectCleanPage(tester);
      await tester.tap(diagnosticsTile);
      await tester.pumpAndSettle();
      _expectCleanPage(tester);
      await _scrollPage(tester);
      _expectCleanPage(tester);
      // The foundation debug variable must be cleared inside the test
      // body: _verifyInvariants runs before addTearDown.
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets(
      'proxy form dialog DNS tile (no key) expands with no type error',
      (tester) async {
        // The real tile: chain_proxy_form.dart:163, inside _ProxyDialog
        // (UsqueDialog). The underlying screen is scrolled first so a
        // real double offset sits in the screen route's bucket; the
        // dialog is a separate route with its own bucket and no
        // PageStorageKey'd scroll view, so the tile must never read it.
        final engine = ChainEngine();
        final app = await hostChain(
          tester,
          engine,
          source: ChainSource.httpProxy,
        );
        // hostChain uses a 1100-tall viewport the screen does not
        // overflow; shrink it so the page really scrolls.
        tester.view.physicalSize = const Size(980, 500);
        await tester.pumpAndSettle();
        await _scrollPage(tester);
        await tester.tap(find.text(app.strings.chain('add_proxy')));
        await tester.pumpAndSettle();
        final dnsTile = find.text(app.strings.chain('dns'));
        expect(dnsTile, findsOneWidget);
        await tester.ensureVisible(dnsTile);
        await tester.pumpAndSettle();
        await tester.tap(dnsTile);
        await tester.pumpAndSettle();
        _expectCleanPage(tester);
        // Close and reopen: the tile Element is recreated on a fresh
        // dialog route and must still expand cleanly.
        await tester.tap(find.text(app.strings.get('cancel')));
        await tester.pumpAndSettle();
        await tester.tap(find.text(app.strings.chain('add_proxy')));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text(app.strings.chain('dns')));
        await tester.pumpAndSettle();
        await tester.tap(find.text(app.strings.chain('dns')));
        await tester.pumpAndSettle();
        _expectCleanPage(tester);
      },
    );

    testWidgets(
      'batch import item tile (ValueKey) expands with no type error',
      (tester) async {
        // The real tile: chain_batch_import.dart:256-257, inside the
        // batch import UsqueDialog. Same structure as the proxy form
        // dialog: separate route bucket, no PageStorageKey'd scroll
        // view, so no double offset can reach the tile.
        final engine = batch.BatchEngine()
          ..pickedFiles = batch.files(['one', 'two']);
        await hostChain(tester, engine);
        // hostChain uses a 1100-tall viewport the screen does not
        // overflow; shrink it so the page really scrolls.
        tester.view.physicalSize = const Size(980, 500);
        await tester.pumpAndSettle();
        await _scrollPage(tester);
        await batch.open(tester);
        expect(batch.item(0), findsOneWidget);
        await batch.expand(tester, 0);
        _expectCleanPage(tester);
        await batch.expand(tester, 1);
        _expectCleanPage(tester);
      },
    );
  });
}
