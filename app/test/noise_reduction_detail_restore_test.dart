// Issue #312: Noise Reduction's "Detail restore mode" (ContraSharpening's
// Repair mode) is shown only with "Restore detail after denoising" ticked, and
// only modes 1-24 (0 is Repair's unlimited copy) reach the panel.
//
// Run with: flutter test test/noise_reduction_detail_restore_test.dart

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vapourbox/models/filter_schema.dart';
import 'package:vapourbox/models/noise_reduction_parameters.dart';
import 'package:vapourbox/models/parameter_converter.dart';
import 'package:vapourbox/services/advanced_mode_service.dart';
import 'package:vapourbox/views/settings/dynamic_filter_panel.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final advanced = AdvancedModeService.instance;
  final schema = FilterSchema.fromJson(
    jsonDecode(File('assets/filters/core/noise_reduction.json').readAsStringSync())
        as Map<String, dynamic>,
  );

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    advanced.resetForTesting();
  });

  Future<void> pumpPanel(WidgetTester tester, NoiseReductionParameters params) async {
    await tester.pumpWidget(
      ChangeNotifierProvider<AdvancedModeService>.value(
        value: advanced,
        child: MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: DynamicFilterPanelCompact(
                schema: schema,
                params: ParameterConverter.fromNoiseReduction(params),
                onChanged: (_) {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  final modeLabel = find.textContaining('Detail restore mode');

  for (final method in [NoiseReductionMethod.smDegrain, NoiseReductionMethod.bm3d]) {
    testWidgets('${method.name}: the mode is hidden with Restore detail off',
        (tester) async {
      await advanced.initialize();
      await advanced.setEnabled(true);
      await pumpPanel(
        tester,
        NoiseReductionParameters(enabled: true, method: method, contraSharpen: false),
      );
      expect(find.text('Restore detail after denoising'), findsOneWidget);
      expect(modeLabel, findsNothing);
      expect(find.text('Detail restore tuning'), findsNothing,
          reason: 'a section with nothing visible is not drawn');
    });

    testWidgets('${method.name}: the mode is shown with Restore detail on',
        (tester) async {
      await advanced.initialize();
      await advanced.setEnabled(true);
      await pumpPanel(
        tester,
        NoiseReductionParameters(enabled: true, method: method, contraSharpen: true),
      );
      expect(modeLabel, findsOneWidget);
    });
  }

  test('the slider offers modes 1-24 only', () {
    final rep = schema.parameters['contraSharpenRep']!;
    expect(rep.min, 1);
    expect(rep.max, 24);
    expect(rep.defaultValue, 13);
  });

  test('a saved mode outside 1-24 reaches the panel clamped, as the worker runs it',
      () {
    for (final (saved, shown) in [(0, 1), (-2, 1), (13, 13), (99, 24)]) {
      final values = ParameterConverter.fromNoiseReduction(
        NoiseReductionParameters(contraSharpen: true, contraSharpenRep: saved),
      ).values;
      expect(values['contraSharpenRep'], shown, reason: 'saved $saved');
    }
  });
}
