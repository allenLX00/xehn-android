import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:usque/models/app_models.dart';
import 'package:usque/screens/settings_screen.dart';
import 'package:usque/state/app_controller.dart';
import 'app_test.dart' show EventEngineClient;
import 'ui_workflow_test.dart' show workflowHost;

/// M6-R4 item 4: the Settings page rebuilt on every AppController
/// notification, because the shell's settings selector record contained
/// `controller.activeProfile` — a fresh instance on every access
/// (`copyWith` allocates; `UsqueProfile` has identity equality), so the
/// record never compared equal and the whole settings subtree rebuilt on
/// every snapshot/traffic tick, including during section-switch animations.
///
/// The test drives five notifications that change nothing settings-relevant
/// and asserts the SettingsScreen widget instance is untouched.
void main() {
  testWidgets(
    'settings page does not rebuild on unrelated controller notifications',
    (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'onboarding_complete': true,
        'update_checks_enabled': false,
      });
      final engine = EventEngineClient();
      final app = AppController(engine);
      await app.initialize();
      await tester.pumpWidget(workflowHost(app));
      await tester.pumpAndSettle();
      app.selectSection(AppSection.settings);
      await tester.pumpAndSettle();
      final before = tester.element(find.byType(SettingsScreen)).widget;
      for (var i = 0; i < 5; i++) {
        app.selectSection(AppSection.settings);
        await tester.pump();
      }
      final after = tester.element(find.byType(SettingsScreen)).widget;
      expect(
        identical(before, after),
        isTrue,
        reason:
            'SettingsScreen rebuilt on notifications that change no settings value',
      );
      app.dispose();
    },
  );
}
