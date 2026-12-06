// `flutter test` entry point. Named widget_test.dart on purpose: it takes the place of the sample test that
// `flutter create` would otherwise generate. The checks live in tool/selftest.dart so they also run with the bare Dart SDK.
import 'package:flutter_test/flutter_test.dart';

import '../tool/selftest.dart' as selftest;

void main() {
  test('muscle engine self-test', () {
    expect(selftest.runAll(), 0);
  });
}
