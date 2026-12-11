import 'package:material_ui/material_ui.dart';
import 'package:firebase_core/firebase_core.dart';
import 'firebase_options.dart';
import 'app.dart';
import 'core/utils/app_settings.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  debugPrint('[boot] 1 binding ok');

  try {
    await Firebase.initializeApp(
      options: DefaultFirebaseOptions.currentPlatform,
    ).timeout(const Duration(seconds: 8));
    debugPrint('[boot] 2 firebase ok');
  } catch (e) {
    debugPrint('[boot] firebase error: $e');
  }

  try {
    await AppSettings.load().timeout(const Duration(seconds: 5));
    debugPrint('[boot] 3 settings ok');
  } catch (e) {
    debugPrint('[boot] settings error: $e');
  }

  debugPrint('[boot] 4 runApp');
  runApp(const SmartSpendApp());
}
