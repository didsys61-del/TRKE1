// TRKE1 release 1.7.19+39: MapLibre maps, field staff tracking, traffic incidents and delivery receipts.
import 'dart:async';
import 'dart:ui' as ui;
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:flutter_background_service_android/flutter_background_service_android.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:local_auth/local_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:maplibre/maplibre.dart' as ml;
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:image_picker/image_picker.dart';
import 'package:record/record.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:path_provider/path_provider.dart';
import 'package:open_filex/open_filex.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:permission_handler/permission_handler.dart' as ph;
import 'package:socket_io_client/socket_io_client.dart' as io;
import 'onesignal_service.dart';
import 'map_style_config.dart';

const apiBase=String.fromEnvironment('API_URL',defaultValue:'https://trke1-backend-production.up.railway.app');

// Release 1.7.14: synchronized community road reports on manager and driver maps.
const String trke1Version = '1.7.19';
const int trke1BuildNumber = 39;
const navy=Color(0xff071b3b),blue=Color(0xff1267e8),orange=Color(0xffff9200),pale=Color(0xfff3f6fb);
// ضع رقم المدير بصيغة دولية، مثال: +9647XXXXXXXXX
const String MANAGER_PHONE = '';
DateTime baghdadNow()=>DateTime.now().toUtc().add(const Duration(hours:3));
DateTime? baghdadDateTime(dynamic value){final d=DateTime.tryParse((value??'').toString());return d==null?null:d.toUtc().add(const Duration(hours:3));}
DateTime baghdadToUtc(DateTime d)=>DateTime.utc(d.year,d.month,d.day,d.hour,d.minute).subtract(const Duration(hours:3));
ml.Feature<ml.Polygon> _trkeZonePolygon(dynamic z){
 final lat=(z['latitude'] as num).toDouble(),lon=(z['longitude'] as num).toDouble();
 final radius=((z['radius_m'] as num?)?.toDouble()??100).clamp(10,50000);
 final latScale=radius/111320.0;
 final lonScale=radius/(111320.0*math.cos(lat*math.pi/180).abs().clamp(.01,1));
 final ring=List<ml.Geographic>.generate(40,(i){final a=2*math.pi*i/40;return ml.Geographic(lon:lon+math.cos(a)*lonScale,lat:lat+math.sin(a)*latScale);});
 ring.add(ring.first);
 return ml.Feature<ml.Polygon>(geometry:ml.Polygon.from([ring]));
}

const secureStore=FlutterSecureStorage();
const bgChannelId='trke1_location_tracking';
final bgNotifications=FlutterLocalNotificationsPlugin();
bool _backgroundTrackingConfigured = false;
Future<void> configureBackgroundTracking() async {
 if (_backgroundTrackingConfigured) return;
 final service=FlutterBackgroundService();
 await service.configure(
  androidConfiguration:AndroidConfiguration(
   onStart:backgroundTrackingEntry,autoStart:false,autoStartOnBoot:false,isForegroundMode:true,
   notificationChannelId:bgChannelId,
   initialNotificationTitle:'TRKE1 — التتبع نشط',
   initialNotificationContent:'يتم إرسال موقعك طوال مدة الشفت',
   foregroundServiceNotificationId:7711,
   foregroundServiceTypes:[AndroidForegroundType.location],
  ),
  iosConfiguration:IosConfiguration(autoStart:false,onForeground:backgroundTrackingEntry,onBackground:backgroundTrackingIosBackground),
 );
 _backgroundTrackingConfigured = true;
}
@pragma('vm:entry-point')
Future<bool> backgroundTrackingIosBackground(ServiceInstance service) async {
 WidgetsFlutterBinding.ensureInitialized();
 ui.DartPluginRegistrant.ensureInitialized();
 return true;
}
@pragma('vm:entry-point')
int? _notificationUserIdFromToken(String token){
 try{
  final parts=token.split('.');
  if(parts.length!=3)return null;
  final payload=jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(parts[1])))) as Map<String,dynamic>;
  return int.tryParse((payload['id']??'').toString());
 }catch(_){return null;}
}
Future<bool> _queueAndFlushLocation(String token, Map<String,dynamic> point) async {
  final prefs=await SharedPreferences.getInstance();
  final sequence=(prefs.getInt('trke1_location_sequence')??0)+1;
  await prefs.setInt('trke1_location_sequence',sequence);
  point['clientSequence']=sequence;
  point['recordedAt'] ??= DateTime.now().toUtc().toIso8601String();
  const queueKey='trke1_location_outbox_v1';
  List<Map<String,dynamic>> pending=[];
  try {
    final raw=prefs.getString(queueKey);
    if(raw!=null&&raw.isNotEmpty) pending=List<Map<String,dynamic>>.from((jsonDecode(raw) as List).whereType<Map>().map((v)=>Map<String,dynamic>.from(v)));
  } catch (_) { pending=[]; }
  final stamp=point['recordedAt'].toString();
  if(!pending.any((item)=>item['recordedAt']==stamp)) pending.add({'recordedAt':stamp,'payload':point});
  if(pending.length>10000) pending=pending.sublist(pending.length-10000);
  await prefs.setString(queueKey,jsonEncode(pending));
  final headers={'Authorization':'Bearer '+token,'Content-Type':'application/json'};
  var sent=0;
  while(pending.isNotEmpty&&sent<100){
    try {
      final response=await http.post(Uri.parse(apiBase+'/locations'),headers:headers,body:jsonEncode(pending.first['payload'])).timeout(const Duration(seconds:8));
      if(response.statusCode==200||response.statusCode==201||response.statusCode==400||response.statusCode==403){
        pending.removeAt(0);
        await prefs.setString(queueKey,jsonEncode(pending));
        sent++;
        continue;
      }
      break;
    } catch (_) { break; }
  }
  return pending.isEmpty;
}

void backgroundTrackingEntry(ServiceInstance service) async {
 WidgetsFlutterBinding.ensureInitialized();
 ui.DartPluginRegistrant.ensureInitialized();
 final notifications=FlutterLocalNotificationsPlugin();
 await notifications.initialize(const InitializationSettings(android:AndroidInitializationSettings('@mipmap/ic_launcher')));
 const alertChannel=AndroidNotificationChannel('trke1_alerts_v2','تنبيهات TRKE1',description:'تنبيهات الإدارة والرسائل المهمة للسائق',importance:Importance.max,playSound:true);
 await notifications.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()?.createNotificationChannel(alertChannel);
 Timer? timer;
 bool sending=false;
 int maintenanceTick=0;
 bool shiftActive=false;
 service.on('stopTracking').listen((_) {timer?.cancel();service.invoke('trackingStopped');service.stopSelf();});
 final storage=const FlutterSecureStorage();
 timer=Timer.periodic(const Duration(seconds:5),(t) async {
  if(sending)return;
  sending=true;
  maintenanceTick++;
  try {
   final prefs=await SharedPreferences.getInstance();
   if(!(prefs.getBool('trke1_bg_tracking_active')??false)){t.cancel();service.stopSelf();return;}
   final token=await storage.read(key:'trke1_session_token');
   if(token==null||token.isEmpty){t.cancel();service.stopSelf();return;}
   final headers={'Authorization':'Bearer '+token,'Content-Type':'application/json'};
   if(maintenanceTick%6==1){
    final messagesResponse=await http.get(Uri.parse(apiBase+'/messages'),headers:headers).timeout(const Duration(seconds:15));
    if(messagesResponse.statusCode==200){
     final userId=_notificationUserIdFromToken(token);
     final payload=jsonDecode(messagesResponse.body) as Map<String,dynamic>;
     final messages=List<Map<String,dynamic>>.from((payload['messages'] as List? ?? const []).whereType<Map>().map((m)=>Map<String,dynamic>.from(m)));
     if(userId!=null){
      final newest=messages.map((m)=>int.tryParse((m['id']??'').toString())??0).fold<int>(0,(a,b)=>a>b?a:b);
      final last=prefs.getInt('trke1_last_notified_message_id');
      if(last==null){
       await prefs.setInt('trke1_last_notified_message_id',newest);
      }else{
       for(final message in messages){
        final id=int.tryParse((message['id']??'').toString())??0;
        final recipient=int.tryParse((message['recipient_id']??'').toString());
        if(id>last&&recipient==userId&&message['read_at']==null){
         final body=(message['body']??'لديك رسالة جديدة من الإدارة').toString();
         if(prefs.getBool('driver_notifications_enabled')??true){await notifications.show(id%2147483647,'تنبيه جديد من الإدارة',body, NotificationDetails(android:AndroidNotificationDetails('trke1_alerts_v2','تنبيهات TRKE1',channelDescription:'تنبيهات الإدارة والرسائل المهمة للسائق',importance:Importance.max,priority:Priority.high,playSound:prefs.getBool('driver_alert_sound')??true)));}
        }
       }
       if(newest>last)await prefs.setInt('trke1_last_notified_message_id',newest);
      }
     }
    }
 
   }
   if(maintenanceTick%3==1){
    final shiftResponse=await http.get(Uri.parse(apiBase+'/shift/current'),headers:headers).timeout(const Duration(seconds:15));
    if(shiftResponse.statusCode>=400)return;
    final shiftData=jsonDecode(shiftResponse.body) as Map<String,dynamic>;
    final shiftRow=shiftData['shift'];
    final endAt=shiftRow is Map?DateTime.tryParse((shiftRow['end_at']??'').toString()):null;
    final active=shiftRow is Map && shiftRow['status']=='active' && endAt!=null && endAt.isAfter(DateTime.now().toUtc());
    shiftActive=active;
    if(!active){await prefs.setBool('trke1_bg_tracking_active',false);t.cancel();service.stopSelf();return;}
 
   }else if(!shiftActive){return;}
   if(!await Geolocator.isLocationServiceEnabled())return;
   final position=await Geolocator.getCurrentPosition(locationSettings:const LocationSettings(accuracy:LocationAccuracy.high)).timeout(const Duration(seconds:20));
   await _queueAndFlushLocation(token,{'latitude':position.latitude,'longitude':position.longitude,'accuracy':position.accuracy,'speed':position.speed*3.6,'heading':position.heading,'recordedAt':position.timestamp.toUtc().toIso8601String()});
  } catch (_) {
  } finally {sending=false;}
 });
}
Future<void> startBackgroundTracking() async {
 await configureBackgroundTracking();
 final prefs=await SharedPreferences.getInstance();
 await prefs.setBool('trke1_bg_tracking_active',true);
 final service=FlutterBackgroundService();
 if(!await service.isRunning())await service.startService();
}
Future<void> stopBackgroundTracking() async {
 final prefs=await SharedPreferences.getInstance();
 await prefs.setBool('trke1_bg_tracking_active',false);
 final service=FlutterBackgroundService();
 if(!await service.isRunning())return;
 final stopped=Completer<void>();
 final subscription=service.on('trackingStopped').listen((_) {if(!stopped.isCompleted)stopped.complete();});
 service.invoke('stopTracking');
 try {await stopped.future.timeout(const Duration(seconds:4));} on TimeoutException {service.invoke('stopTracking');}
 await subscription.cancel();
 for(var attempt=0;attempt<10;attempt++){
  if(!await service.isRunning())break;
  await Future<void>.delayed(const Duration(milliseconds:200));
 }
}
final ValueNotifier<ThemeMode> appThemeMode=ValueNotifier(ThemeMode.light);
final ValueNotifier<Locale> appLocale=ValueNotifier(const Locale('ar'));
String t(String ar,String en)=>appLocale.value.languageCode=='ar'?ar:en;
Future<void> toggleAppTheme()async{final p=await SharedPreferences.getInstance();appThemeMode.value=appThemeMode.value==ThemeMode.dark?ThemeMode.light:ThemeMode.dark;await p.setBool('trke1_dark_theme',appThemeMode.value==ThemeMode.dark);}
Future<void> toggleAppLanguage()async{final p=await SharedPreferences.getInstance();appLocale.value=appLocale.value.languageCode=='ar'?const Locale('en'):const Locale('ar');await p.setString('trke1_language',appLocale.value.languageCode);}
Future<void> playDriverAlertSound()async{try{final p=await SharedPreferences.getInstance();if(!(p.getBool('driver_alert_sound')??true))return;final tone=p.getString('driver_alert_tone')??'alert';await SystemSound.play(tone=='click'?SystemSoundType.click:SystemSoundType.alert);}catch(_){}}
final localAuth=LocalAuthentication();
Future<void> _runStartupStep(String name, Future<void> Function() step) async {
 try {
  await step();
 } catch (error, stackTrace) {
  debugPrint('TRKE1 startup step failed ($name): $error');
  debugPrintStack(stackTrace: stackTrace);
 }
}

Future<void> _initializeOptionalServices() async {
  await _runStartupStep('notification channels', () async {
    const channel = AndroidNotificationChannel(
      bgChannelId,
      'تتبع TRKE1',
      description: 'إشعار دائم أثناء دوام السائق',
      importance: Importance.low,
    );
    const alertChannel = AndroidNotificationChannel(
      'trke1_alerts_v2',
      'تنبيهات TRKE1',
      description: 'تنبيهات الإدارة والرسائل المهمة للسائق',
      importance: Importance.max,
      playSound: true,
    );
    final androidNotifications = bgNotifications
        .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    await androidNotifications?.createNotificationChannel(channel);
    await androidNotifications?.createNotificationChannel(alertChannel);
    await androidNotifications?.requestNotificationsPermission();
  });

  await _runStartupStep('OneSignal initialization', () async {
    await OneSignalService.initialize();
    await OneSignalService.requestPermission();
  });
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  FlutterError.onError = (details) {
    FlutterError.presentError(details);
    debugPrint('TRKE1 Flutter error: ${details.exception}');
  };
  ui.PlatformDispatcher.instance.onError = (error, stackTrace) {
    debugPrint('TRKE1 uncaught platform error: $error');
    debugPrintStack(stackTrace: stackTrace);
    return true;
  };

  // Render the first Flutter frame before touching any optional native plugin.
  runApp(const TRKE1App(home: StartupGate()));

  WidgetsBinding.instance.addPostFrameCallback((_) {
    unawaited(_initializeOptionalServices());
  });
}

class StartupGate extends StatefulWidget {
  const StartupGate({super.key});

  @override
  State<StartupGate> createState() => _StartupGateState();
}

class _StartupGateState extends State<StartupGate> {
  Widget? _destination;
  bool _loading = true;
  bool _downloadingUpdate = false;
  double _downloadProgress = 0;
  String? _updateDownloadError;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_restoreSession());
    });
  }

  Future<void> _restoreSession() async {
    Widget destination = const LoginPage();
    try {
      await _runStartupStep('saved preferences', () async {
        final preferences = await SharedPreferences.getInstance();
        appThemeMode.value = preferences.getBool('trke1_dark_theme') == false
            ? ThemeMode.light
            : ThemeMode.dark;
        appLocale.value = Locale(preferences.getString('trke1_language') ?? 'ar');
      });

      String? saved;
      try {
        saved = await secureStore.read(key: 'trke1_session_token');
        final bioEnabled =
            await secureStore.read(key: 'trke1_biometric_enabled') == 'true';
        if (saved != null && saved.isNotEmpty) {
          // Avoid invoking the native biometric activity during cold start.
          // When biometrics are enabled, keep the user on LoginPage where the
          // explicit biometric button can be used; this avoids device-specific
          // native startup failures on some Android builds.
          if (bioEnabled) {
            destination = const LoginPage();
          } else {
            Api.token = saved;
            final me = await Api.call('GET', '/me').timeout(
              const Duration(seconds: 12),
            );
            Api.user = Map<String, dynamic>.from(me['user']);
            await OneSignalService.setIdentity(Api.user!);
            destination = Api.user!['role'] == 'manager'
                ? const ManagerPage()
                : const DriverPage();
          }
        }
      } catch (error, stackTrace) {
        debugPrint('TRKE1 session restore failed; showing login: $error');
        debugPrintStack(stackTrace: stackTrace);
        Api.token = null;
        Api.user = null;
      }
    } catch (error, stackTrace) {
      debugPrint('TRKE1 startup preferences failed: $error');
      debugPrintStack(stackTrace: stackTrace);
    }

    if (!mounted) return;
    if (!mounted) return;
    setState(() {
      _destination = destination;
      _loading = false;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_checkForUpdate());
    });
  }

  Future<void> _downloadAndInstallUpdate(String downloadUrl, int remoteBuild, StateSetter setDialogState) async {
    final client = http.Client();
    setDialogState(() {
      _downloadingUpdate = true;
      _downloadProgress = 0;
      _updateDownloadError = null;
    });
    try {
      final response = await client.send(http.Request('GET', Uri.parse(downloadUrl))).timeout(const Duration(minutes: 2));
      if (response.statusCode != 200) throw Exception('تعذر تنزيل التحديث (HTTP \${response.statusCode})');
      final totalBytes = response.contentLength ?? 0;
      final directory = await getApplicationSupportDirectory();
      final apkFile = File('\${directory.path}/trke1-update-$remoteBuild.apk');
      if (await apkFile.exists()) await apkFile.delete();
      final sink = apkFile.openWrite();
      var receivedBytes = 0;
      try {
        await for (final chunk in response.stream) {
          sink.add(chunk);
          receivedBytes += chunk.length;
          if (totalBytes > 0) setDialogState(() => _downloadProgress = (receivedBytes / totalBytes).clamp(0.0, 1.0));
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      if (receivedBytes < 1024) throw Exception('ملف التحديث غير مكتمل أو غير صالح.');
      final header = await apkFile.openRead(0, 4).fold<List<int>>(<int>[], (bytes, chunk) => bytes..addAll(chunk));
      if (header.length < 4 || header[0] != 0x50 || header[1] != 0x4b) {
        await apkFile.delete();
        throw Exception('الملف الذي تم تنزيله ليس ملف APK صالحاً.');
      }
      setDialogState(() => _downloadProgress = 1);
      await OpenFilex.open(apkFile.path, type: 'application/vnd.android.package-archive');
    } catch (error) {
      setDialogState(() => _updateDownloadError = error.toString().replaceFirst('Exception: ', ''));
    } finally {
      client.close();
      setDialogState(() => _downloadingUpdate = false);
    }
  }

  Future<void> _checkForUpdate() async {
    try {
      final response = await http.get(Uri.parse('$apiBase/app/version')).timeout(const Duration(seconds: 8));
      if (response.statusCode != 200 || !mounted) return;
      final data = jsonDecode(response.body) as Map<String, dynamic>;
      final remoteVersion = (data['version'] ?? '').toString();
      final remoteBuild = int.tryParse((data['buildNumber'] ?? '0').toString()) ?? 0;
      final downloadUrl = (data['downloadUrl'] ?? '').toString();
      if (remoteVersion.isEmpty || downloadUrl.isEmpty) return;
      int compareVersion(String a, String b) {
        final aa = a.split('.').map((v) => int.tryParse(v) ?? 0).toList();
        final bb = b.split('.').map((v) => int.tryParse(v) ?? 0).toList();
        for (var i = 0; i < 3; i++) {
          final av = i < aa.length ? aa[i] : 0;
          final bv = i < bb.length ? bb[i] : 0;
          if (av != bv) return av.compareTo(bv);
        }
        return 0;
      }
      final newer = compareVersion(remoteVersion, trke1Version) > 0 ||
          (remoteVersion == trke1Version && remoteBuild > trke1BuildNumber);
      if (!newer || !mounted) return;
      final force = data['forceUpdate'] == true;
      await showDialog<void>(
        context: context,
        barrierDismissible: !force && !_downloadingUpdate,
        builder: (dialogContext) => StatefulBuilder(
          builder: (dialogContext, setDialogState) => PopScope(canPop: !_downloadingUpdate && !force, child: AlertDialog(
            icon: const Icon(Icons.system_update_alt, size: 34),
            title: const Text('يتوفر تحديث جديد لتطبيق TRKE1'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'الإصدار الحالي: $trke1Version\n'
                  'الإصدار الجديد: $remoteVersion\n'
                  '${data['releaseNotes'] ?? 'يتضمن التحديث تحسينات وإصلاحات.'}',
                  textAlign: TextAlign.right,
                ),
                if (_downloadingUpdate) ...[
                  const SizedBox(height: 18),
                  LinearProgressIndicator(value: _downloadProgress > 0 ? _downloadProgress : null),
                  const SizedBox(height: 8),
                  Text(_downloadProgress > 0 ? 'جارٍ تنزيل التحديث: ${(_downloadProgress * 100).round()}%' : 'جارٍ الاتصال وتنزيل التحديث...'),
                ],
                if (_updateDownloadError != null) ...[
                  const SizedBox(height: 12),
                  Text(_updateDownloadError!, style: TextStyle(color: Theme.of(context).colorScheme.error), textAlign: TextAlign.center),
                ],
              ],
            ),
            actions: [
              if (!force) TextButton(onPressed: _downloadingUpdate ? null : () => Navigator.pop(dialogContext), child: const Text('لاحقاً')),
              FilledButton.icon(
                onPressed: _downloadingUpdate ? null : () => _downloadAndInstallUpdate(downloadUrl, remoteBuild, setDialogState),
                icon: const Icon(Icons.download),
                label: Text(_downloadingUpdate ? 'جارٍ التنزيل...' : 'تنزيل وتثبيت التحديث'),
              ),
            ],
          )),
        ),
      );
    } catch (error) {
      debugPrint('TRKE1 update check skipped: $error');
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Scaffold(
        body: Center(child: CircularProgressIndicator()),
      );
    }
    return _destination ?? const LoginPage();
  }
}

class TRKE1App extends StatelessWidget{
 const TRKE1App({super.key,required this.home});final Widget home;
 @override Widget build(BuildContext c)=>ValueListenableBuilder<ThemeMode>(valueListenable:appThemeMode,builder:(context,mode,_)=>ValueListenableBuilder<Locale>(valueListenable:appLocale,builder:(context,locale,_)=>MaterialApp(title:'TRKE1',locale:locale,debugShowCheckedModeBanner:false,themeMode:mode,theme:ThemeData(useMaterial3:true,scaffoldBackgroundColor:pale,colorScheme:ColorScheme.fromSeed(seedColor:blue),appBarTheme:const AppBarTheme(backgroundColor:navy,foregroundColor:Colors.white)),darkTheme:ThemeData(useMaterial3:true,brightness:Brightness.dark,colorScheme:ColorScheme.fromSeed(seedColor:blue,brightness:Brightness.dark),appBarTheme:const AppBarTheme(backgroundColor:Color(0xff071b3b),foregroundColor:Colors.white)),builder:(context,child)=>MediaQuery(data:MediaQuery.of(context).copyWith(alwaysUse24HourFormat:false),child:Directionality(textDirection:locale.languageCode=='ar'?TextDirection.rtl:TextDirection.ltr,child:child??const SizedBox())),home:home)));
}
class Api{
 static String? token;static Map<String,dynamic>? user;
 static Map<String,String> get headers=>{'Content-Type':'application/json',if(token!=null)'Authorization':'Bearer '+token!};
 static Future<Map<String,dynamic>> call(String method,String path,[Map<String,dynamic>? data])async{
  final uri=Uri.parse(apiBase+path);late http.Response r;
  if(method=='POST')r=await http.post(uri,headers:headers,body:jsonEncode(data)).timeout(const Duration(seconds:20));
  else if(method=='PATCH')r=await http.patch(uri,headers:headers,body:jsonEncode(data)).timeout(const Duration(seconds:20));
  else r=await http.get(uri,headers:headers).timeout(const Duration(seconds:20));
  Map<String,dynamic> b;
  try{
   final decoded=jsonDecode(utf8.decode(r.bodyBytes));
   if(decoded is! Map)throw const FormatException('استجابة الخادم ليست كائن JSON');
   b=Map<String,dynamic>.from(decoded);
  }catch(_){
   final body=r.body.trimLeft();
   final isHtml=body.startsWith('<!DOCTYPE')||body.startsWith('<html')||r.headers['content-type']?.toLowerCase().contains('text/html')==true;
   final detail=isHtml?'الخادم أعاد صفحة HTML بدلاً من JSON؛ قد تكون واجهة API غير منشورة أو أن المسار غير متاح (HTTP ${r.statusCode}).':'استجابة الخادم غير صالحة (HTTP ${r.statusCode}).';
   throw Exception(detail);
  }
  if(r.statusCode>=400)throw Exception(b['error']??'تعذر تنفيذ الطلب (HTTP ${r.statusCode})');
  return b;
 }
}
Future<void> logout(BuildContext c) async {await OneSignalService.clearIdentity();Api.token=null;Api.user=null;await secureStore.delete(key:'trke1_session_token');if(c.mounted)Navigator.pushAndRemoveUntil(c,MaterialPageRoute(builder:(_)=>const LoginPage()),(_)=>false);}
Future<void> manageBiometrics(BuildContext c) async {
 try{
  if(!await localAuth.isDeviceSupported()||!await localAuth.canCheckBiometrics){if(c.mounted)ScaffoldMessenger.of(c).showSnackBar(const SnackBar(content:Text('هذا الهاتف لا يوفر بصمة أو تعرفاً حيوياً متاحاً للتطبيق.')));return;}
  final enabled=await secureStore.read(key:'trke1_biometric_enabled')=='true';
  if(enabled){await secureStore.write(key:'trke1_biometric_enabled',value:'false');if(c.mounted)ScaffoldMessenger.of(c).showSnackBar(const SnackBar(content:Text('تم إيقاف الدخول بالبصمة.')));return;}
  if((await localAuth.getAvailableBiometrics()).isEmpty){if(c.mounted)ScaffoldMessenger.of(c).showSnackBar(const SnackBar(content:Text('لم يتم إعداد بصمة أو وجه في إعدادات الهاتف.')));return;}
  final ok=await localAuth.authenticate(localizedReason:'أكد هويتك لتفعيل الدخول السريع إلى TRKE1',options:const AuthenticationOptions(biometricOnly:true,stickyAuth:true));
  if(ok){await secureStore.write(key:'trke1_biometric_enabled',value:'true');if(c.mounted)ScaffoldMessenger.of(c).showSnackBar(const SnackBar(content:Text('تم تفعيل الدخول بالبصمة أو الوجه.')));}
 }on PlatformException catch(e){if(c.mounted)ScaffoldMessenger.of(c).showSnackBar(SnackBar(content:Text('تعذر استخدام القياسات الحيوية: '+e.message.toString())));}
}
class LoginPage extends StatefulWidget{const LoginPage({super.key});@override State<LoginPage> createState()=>_LoginState();}
class _LoginState extends State<LoginPage>{
 bool savedBiometric=false;
 @override void initState(){super.initState();secureStore.read(key:'trke1_session_token').then((v){if(mounted)setState(()=>savedBiometric=v!=null);});}
 final u=TextEditingController(),p=TextEditingController();bool busy=false,hide=true;String? error;
 Future<void> login()async{setState(()=>{busy=true,error=null});try{final d=await Api.call('POST','/auth/login',{'username':u.text.trim(),'password':p.text});Api.token=d['token'];Api.user=Map<String,dynamic>.from(d['user']);await OneSignalService.setIdentity(Api.user!);await secureStore.write(key:'trke1_session_token',value:Api.token);if(!mounted)return;
 final enable=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(title:const Text('تفعيل الدخول بالبصمة أو الوجه؟'),content:const Text('يمكنك فتح TRKE1 لاحقاً ببصمة الإصبع أو التعرف على الوجه بدلاً من كتابة كلمة المرور. الميزة اختيارية ويمكن إيقافها من إعدادات الدخول.'),actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('ليس الآن')),FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('تفعيل'))]));
 if(enable==true)await manageBiometrics(context);
 if(!mounted)return;Navigator.pushReplacement(context,MaterialPageRoute(builder:(_)=>Api.user!['role']=='manager'?const ManagerPage():const DriverPage()));}catch(e){if(mounted)setState(()=>error=e.toString().replaceFirst('Exception: ',''));}finally{if(mounted)setState(()=>busy=false);}}
 @override void dispose(){u.dispose();p.dispose();super.dispose();}
 @override Widget build(BuildContext c)=>Scaffold(body:Container(decoration:const BoxDecoration(gradient:LinearGradient(begin:Alignment.topCenter,end:Alignment.bottomCenter,colors:[navy,Color(0xff164a87)])),child:SafeArea(child:Center(child:SingleChildScrollView(padding:const EdgeInsets.all(22),child:ConstrainedBox(constraints:const BoxConstraints(maxWidth:430),child:Column(children:[
 const SizedBox(height:35),Container(width:88,height:88,decoration:BoxDecoration(color:orange,borderRadius:BorderRadius.circular(26)),child:const Icon(Icons.delivery_dining,size:58,color:navy)),const SizedBox(height:14),const Text('TRKE1',style:TextStyle(color:Colors.white,fontSize:38,fontWeight:FontWeight.w900,letterSpacing:2)),const Text('منصة تتبع سائقي التوصيل الذكية',style:TextStyle(color:Colors.white70)),const SizedBox(height:32),
 Container(padding:const EdgeInsets.all(22),decoration:BoxDecoration(color:Colors.white,borderRadius:BorderRadius.circular(24)),child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
 const Text('مرحباً بعودتك',textAlign:TextAlign.right,style:TextStyle(fontSize:23,fontWeight:FontWeight.bold,color:navy)),const SizedBox(height:6),const Text('سجّل الدخول لمتابعة عمليات التوصيل',textAlign:TextAlign.right,style:TextStyle(color:Colors.black54)),const SizedBox(height:20),
 TextField(controller:u,textAlign:TextAlign.right,decoration:InputDecoration(labelText:'اسم المستخدم',prefixIcon:const Icon(Icons.person_outline),filled:true,fillColor:pale,border:OutlineInputBorder(borderRadius:BorderRadius.circular(14),borderSide:BorderSide.none))),
 const SizedBox(height:13),TextField(controller:p,obscureText:hide,textAlign:TextAlign.right,onSubmitted:(_)=>login(),decoration:InputDecoration(labelText:'كلمة المرور',prefixIcon:const Icon(Icons.lock_outline),suffixIcon:IconButton(onPressed:()=>setState(()=>hide=!hide),icon:Icon(hide?Icons.visibility:Icons.visibility_off)),filled:true,fillColor:pale,border:OutlineInputBorder(borderRadius:BorderRadius.circular(14),borderSide:BorderSide.none))),
 if(error!=null)Padding(padding:const EdgeInsets.only(top:10),child:Text(error!,textAlign:TextAlign.right,style:const TextStyle(color:Colors.red))),const SizedBox(height:18),SizedBox(height:52,child:FilledButton(style:FilledButton.styleFrom(backgroundColor:orange,foregroundColor:navy),onPressed:busy?null:login,child:busy?const CircularProgressIndicator():const Text('تسجيل الدخول',style:TextStyle(fontWeight:FontWeight.bold,fontSize:16)))),
 if(savedBiometric)Padding(padding:const EdgeInsets.only(top:10),child:OutlinedButton.icon(onPressed:busy?null:()async{try{final ok=await localAuth.authenticate(localizedReason:'افتح حسابك في TRKE1',options:const AuthenticationOptions(biometricOnly:true,stickyAuth:true));if(!ok)return;final token=await secureStore.read(key:'trke1_session_token');if(token==null)return;Api.token=token;final me=await Api.call('GET','/me');Api.user=Map<String,dynamic>.from(me['user']);await OneSignalService.setIdentity(Api.user!);if(!mounted)return;Navigator.pushReplacement(context,MaterialPageRoute(builder:(_)=>Api.user!['role']=='manager'?const ManagerPage():const DriverPage()));}catch(_){if(mounted)setState(()=>error='تعذر الدخول بالبصمة، استخدم كلمة المرور.');}},icon:const Icon(Icons.fingerprint),label:const Text('الدخول بالبصمة أو الوجه')))
 ])),const SizedBox(height:24),const Text('تتبّع • أدر • طوّر عملك',style:TextStyle(color:Colors.white70))
 ])))))));
}
class ManagerPage extends StatefulWidget{const ManagerPage({super.key});@override State<ManagerPage> createState()=>_ManagerState();}
class _ManagerState extends State<ManagerPage> with WidgetsBindingObserver{
 List<dynamic> drivers=[],locations=[],zones=[],shiftRequests=[],roadReports=[];final Set<String> reviewingShiftRequests={};Map<String,double> distances={};Timer? timer;io.Socket? socket;int tab=0;bool loading=false;String? error;String driverSearch='';String driverFilter='all';String? focusDriverId;List<Map<String,dynamic>> reportRows=[];String reportDate='${baghdadNow().year.toString().padLeft(4,'0')}-${baghdadNow().month.toString().padLeft(2,'0')}-${baghdadNow().day.toString().padLeft(2,'0')}';bool reportLoading=false;String? reportError;
 @override void initState(){super.initState();WidgetsBinding.instance.addObserver(this);load();timer=Timer.periodic(const Duration(seconds:5),(_)=>load());socket=io.io(apiBase,io.OptionBuilder().setTransports(['websocket']).setAuth({'token':Api.token}).disableAutoConnect().build());socket!.on('message:new',(_){SystemSound.play(SystemSoundType.alert);});socket!.on('road-report:new',(_){loadRoadReports();});socket!.on('road-report:confirmed',(_){loadRoadReports();});socket!.on('road-report:closed',(_){loadRoadReports();});socket!.on('driver:location',(v){if(!mounted)return;final i=locations.indexWhere((x)=>x['driver_id'].toString()==v['driverId'].toString());final row={'driver_id':v['driverId'],'full_name':v['fullName'],'latitude':v['latitude'],'longitude':v['longitude'],'recorded_at':v['recordedAt']};setState(()=>i<0?locations=[...locations,row]:locations[i]=row);});socket!.on('geofence:alert',(v){if(!mounted)return;ScaffoldMessenger.of(context).showSnackBar(SnackBar(backgroundColor:Colors.deepOrange,content:Text('تنبيه منطقة جغرافية: خرج السائق ${v['fullName']??''} من النطاق المحدد')));});socket!.connect();}
 @override void didChangeAppLifecycleState(AppLifecycleState state){if(state==AppLifecycleState.resumed){socket?.connect();load();}}
 @override void dispose(){WidgetsBinding.instance.removeObserver(this);timer?.cancel();socket?.dispose();super.dispose();}
 Future<void> load()async{if(loading)return;loading=true;try{
  final a=await Future.wait([Api.call('GET','/drivers'),Api.call('GET','/locations/latest'),Api.call('GET','/zones'),Api.call('GET','/shift/request')]);
  List<dynamic> reports=[];try{final rr=await Api.call('GET','/road-reports');reports=List<dynamic>.from(rr['reports']??[]);}catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تعذر تحميل بلاغات الطريق: '+e.toString().replaceFirst('Exception: ',''))));}
  final ds=List<dynamic>.from(a[0]['drivers']??[]);final ls=List<dynamic>.from(a[1]['locations']??[]);final zs=List<dynamic>.from(a[2]['zones']??[]);final requests=List<dynamic>.from(a[3]['requests']??[]);final dist=<String,double>{};await Future.wait(ds.map((d)async{try{final x=await Api.call('GET','/drivers/'+d['id'].toString()+'/distance-today');dist[d['id'].toString()]=(x['distanceKm'] as num).toDouble();}catch(_){}}));if(mounted)setState(()=>{drivers=ds,locations=ls,zones=zs,shiftRequests=requests,roadReports=reports,distances=dist,error=null});if(mounted)await loadReports();}catch(e){if(mounted)setState(()=>error=e.toString());}finally{loading=false;}}
 Future<void> loadRoadReports()async{try{final r=await Api.call('GET','/road-reports');if(mounted)setState(()=>roadReports=List<dynamic>.from(r['reports']??[]));}catch(_){}}
 Future<void> closeRoadReport(dynamic report)async{try{await Api.call('PATCH','/road-reports/${report['id']}/close',{'reason':'manager_review'});await loadRoadReports();if(mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('تم إغلاق البلاغ وإزالته من الخريطتين.')));}catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(e.toString().replaceFirst('Exception: ',''))));}}
 Future<void> loadReports()async{if(reportLoading)return;setState(()=>{reportLoading=true,reportError=null});try{final rows=await Future.wait(drivers.map((d)async{final x=await Api.call('GET','/drivers/${d['id']}/daily-report?date=$reportDate');return Map<String,dynamic>.from(x);}));if(mounted)setState(()=>reportRows=rows);}catch(e){if(mounted)setState(()=>reportError=e.toString().replaceFirst('Exception: ',''));}finally{if(mounted)setState(()=>reportLoading=false);}}
 Future<void> sendDriverWarning(dynamic d)async{
  final choice=await showModalBottomSheet<String>(context:context,builder:(ctx)=>SafeArea(child:Column(mainAxisSize:MainAxisSize.min,children:[
   const Padding(padding:EdgeInsets.all(16),child:Text('إرسال تنبيه صوتي للسائق',style:TextStyle(fontWeight:FontWeight.bold,fontSize:18))),
   for(final item in <MapEntry<String,String>>[const MapEntry('⚠️ تنبيه إداري: يرجى الإسراع بأمان، يوجد تأخير في التوصيل.','تأخر في التوصيل'),const MapEntry('⚠️ تنبيه إداري: يرجى مراجعة سرعة التقدم وإبلاغ الإدارة عن أي عائق.','بطء في التقدم'),const MapEntry('⚠️ تنبيه إداري: يرجى التواصل مع الإدارة فوراً.','طلب تواصل عاجل')])
    ListTile(leading:const Icon(Icons.notifications_active,color:Colors.deepOrange),title:Text(item.value,textAlign:TextAlign.right),onTap:()=>Navigator.pop(ctx,item.key))
  ])));
  if(choice==null)return;
  try{await Api.call('POST','/messages',{'recipientId':d['id'],'body':choice});if(mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('تم إرسال التنبيه وسيصدر صوت لدى السائق إذا لم يكتم التنبيهات')));}
  catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(e.toString().replaceFirst('Exception: ',''))));}
 }
 Future<void> reviewShiftRequest(dynamic r,bool approve)async{
  final id=(r['id']??'').toString();
  if(id.isEmpty||!reviewingShiftRequests.add(id))return;
  if(mounted)setState((){});
  try{
   await Api.call('PATCH','/shift/request/$id',{'decision':approve?'approved':'rejected'});
   if(!mounted)return;
   ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(approve?'تمت الموافقة على طلب الدوام':'تم رفض طلب الدوام')));
   await load();
  }catch(e){
   if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تعذر مراجعة الطلب: ${e.toString().replaceFirst('Exception: ','')}')));
  }finally{
   reviewingShiftRequests.remove(id);
   if(mounted)setState((){});
  }
 }
Future<void> addDriver() async {
  final n=TextEditingController(),u=TextEditingController(),p=TextEditingController();
  String role='driver';
  final ok=await showDialog<bool>(context:context,builder:(dialogContext)=>StatefulBuilder(builder:(ctx,setDialogState)=>AlertDialog(
   title:Text(role=='employee'?'إضافة موظف ميداني':'إضافة سائق'),
   content:Column(mainAxisSize:MainAxisSize.min,children:[
    DropdownButtonFormField<String>(value:role,decoration:const InputDecoration(labelText:'نوع الحساب'),items:const [
     DropdownMenuItem(value:'driver',child:Text('سائق دراجة نارية')),
     DropdownMenuItem(value:'employee',child:Text('موظف ميداني')),
    ],onChanged:(value)=>setDialogState(()=>role=value??'driver')),
    TextField(controller:n,decoration:const InputDecoration(labelText:'الاسم الكامل')),
    TextField(controller:u,decoration:const InputDecoration(labelText:'اسم المستخدم')),
    TextField(controller:p,decoration:const InputDecoration(labelText:'كلمة المرور (8 أحرف على الأقل)')),
   ]),
   actions:[TextButton(onPressed:()=>Navigator.pop(dialogContext,false),child:const Text('إلغاء')),FilledButton(onPressed:()=>Navigator.pop(dialogContext,true),child:const Text('إنشاء'))],
  )));
  if(ok==true){
   try{await Api.call('POST','/drivers',{'fullName':n.text.trim(),'username':u.text.trim(),'password':p.text,'role':role});await load();}
   catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(e.toString())));}
  }
  n.dispose();u.dispose();p.dispose();
 }
 Future<void> toggle(dynamic d)async{try{await Api.call('PATCH','/drivers/'+d['id'].toString(),{'active':d['active']!=true});await load();}catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(e.toString())));}}
 Future<void> driverWorkSettings() async {
  await showModalBottomSheet<void>(context:context,isScrollControlled:true,backgroundColor:pale,builder:(sheetContext)=>SafeArea(child:Padding(padding:const EdgeInsets.all(16),child:Column(mainAxisSize:MainAxisSize.min,children:[
   Row(children:[const Icon(Icons.schedule,color:orange),const SizedBox(width:8),const Expanded(child:Text('إعدادات دوام الميدانيين',style:TextStyle(fontSize:19,fontWeight:FontWeight.bold,color:navy))),IconButton(onPressed:()=>Navigator.pop(sheetContext),icon:const Icon(Icons.close))]),
   const SizedBox(height:6),
   const Text('حدد لكل سائق ساعة بداية الدوام وعدد ساعات العمل. سيحسب التطبيق وقت النهاية تلقائياً وفق توقيت بغداد، ويمكنك تعديل الجدول متى شئت.',textAlign:TextAlign.right,style:TextStyle(color:Colors.black54)),
   const SizedBox(height:12),
   Flexible(child:drivers.isEmpty?const Padding(padding:EdgeInsets.all(20),child:Text('لا يوجد سائقون')):ListView.separated(shrinkWrap:true,itemCount:drivers.length,separatorBuilder:(_,__)=>const Divider(height:1),itemBuilder:(ctx,i){final d=drivers[i];return Card(color:Theme.of(context).colorScheme.surface,elevation:0,child:ListTile(leading:const CircleAvatar(backgroundColor:Color(0xfffff0df),child:Icon(Icons.delivery_dining,color:orange)),title:Text((d['full_name']??d['fullName']??'سائق').toString(),textAlign:TextAlign.right),subtitle:Text('@'+(d['username']??'').toString(),textAlign:TextAlign.right),trailing:const Icon(Icons.edit_calendar,color:blue),onTap:()=>scheduleShift(d)));})),
  ]))));
 }

 Future<void> scheduleShift(dynamic d) async {
  final start=await showTimePicker(context:context,initialTime:const TimeOfDay(hour:13,minute:0),helpText:'ساعة بداية الدوام — توقيت بغداد');
  if(start==null||!mounted)return;
  int durationHours=10;
  final chosen=await showDialog<int>(context:context,builder:(dialogContext)=>StatefulBuilder(builder:(ctx,setDialogState)=>AlertDialog(
   title:const Text('مدة دوام السائق'),
   content:Column(mainAxisSize:MainAxisSize.min,crossAxisAlignment:CrossAxisAlignment.stretch,children:[
    const Text('اختر عدد ساعات العمل من وقت البداية المحدد:',textAlign:TextAlign.right),
    const SizedBox(height:12),
    DropdownButtonFormField<int>(value:durationHours,decoration:const InputDecoration(labelText:'مدة الدوام',border:OutlineInputBorder()),items:const [3,4,5,6,8,10,12].map((h)=>DropdownMenuItem(value:h,child:Text('$h ساعات'))).toList(),onChanged:(v){if(v!=null)setDialogState(()=>durationHours=v);}),
   ]),
   actions:[TextButton(onPressed:()=>Navigator.pop(dialogContext),child:const Text('إلغاء')),FilledButton(onPressed:()=>Navigator.pop(dialogContext,durationHours),child:const Text('اعتماد'))],
  )));
  if(chosen==null||!mounted)return;
  final now=baghdadNow();
  var startBaghdad=DateTime.utc(now.year,now.month,now.day,start.hour,start.minute);
  if(!startBaghdad.isAfter(now))startBaghdad=startBaghdad.add(const Duration(days:1));
  final endBaghdad=startBaghdad.add(Duration(hours:chosen));
  final startUtc=baghdadToUtc(startBaghdad).toIso8601String();
  final endUtc=baghdadToUtc(endBaghdad).toIso8601String();
  try{
   await Api.call('POST','/drivers/'+d['id'].toString()+'/shifts',{'startAt':startUtc,'endAt':endUtc});
   if(!mounted)return;
   ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تم ضبط دوام ${(d['full_name']??d['fullName']??'السائق').toString()} من ${start.hour.toString().padLeft(2,'0')}:${start.minute.toString().padLeft(2,'0')} لمدة $chosen ساعات — توقيت بغداد')));
   await load();
  }catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(e.toString().replaceFirst('Exception: ',''))));}
 }

  @override Widget build(BuildContext c){final pages=[home(),mapView(),driverList(),reports(),const AIManagerPage(),const AdminBroadcastPage()];return Scaffold(appBar:AppBar(title:const Row(children:[Icon(Icons.local_shipping,color:orange),SizedBox(width:8),Text('TRKE1')]),actions:[IconButton(tooltip:'الإشعارات',onPressed:()=>setState(()=>tab=0),icon:Badge(isLabelVisible:shiftRequests.isNotEmpty,label:Text(shiftRequests.length.toString()),child:const Icon(Icons.notifications_none))),PopupMenuButton<String>(tooltip:'الإعدادات',onSelected:(v)async{if(v=='schedule')await driverWorkSettings();else if(v=='automation'){await Navigator.push(context,MaterialPageRoute(builder:(_)=>AutomationPage(drivers:drivers)));}else if(v=='language')await toggleAppLanguage();else if(v=='theme')await toggleAppTheme();else if(v=='bio')await manageBiometrics(context);else if(v=='out')logout(context);},itemBuilder:(_)=>[const PopupMenuItem(value:'schedule',child:Text('إعدادات دوام الميدانيين')),const PopupMenuItem(value:'automation',child:Text('الأتمتة — بطاقات الموظفين')),const PopupMenuItem(value:'language',child:Text('تغيير اللغة')),PopupMenuItem(value:'theme',child:Text(appThemeMode.value==ThemeMode.dark?'الوضع النهاري':'الوضع الليلي')),const PopupMenuItem(value:'bio',child:Text('إعدادات البصمة والوجه')),const PopupMenuItem(value:'out',child:Text('تسجيل الخروج'))])]),body:pages[tab],floatingActionButton:tab==2?FloatingActionButton.extended(backgroundColor:orange,foregroundColor:navy,onPressed:addDriver,icon:const Icon(Icons.person_add),label:const Text('إضافة موظف أو سائق')):null,bottomNavigationBar:NavigationBar(selectedIndex:tab,onDestinationSelected:(v)=>setState(()=>tab=v),destinations:const[NavigationDestination(icon:Icon(Icons.dashboard_outlined),label:'الرئيسية'),NavigationDestination(icon:Icon(Icons.map_outlined),label:'الخريطة'),NavigationDestination(icon:Icon(Icons.groups_outlined),label:'الميدانيون'),NavigationDestination(icon:Icon(Icons.analytics_outlined),label:'التقارير'),NavigationDestination(icon:Icon(Icons.auto_awesome),label:'المساعد الذكي'),NavigationDestination(icon:Icon(Icons.campaign_outlined),label:'التنبيهات') ]));}
 Future<void> showDriverDetails(dynamic d,{dynamic location})async{
  final matches=locations.where((l)=>l['driver_id'].toString()==d['id'].toString()).toList();
  final found=location??(matches.isEmpty?null:matches.first);
  if(!mounted)return;
  await Navigator.push(context,MaterialPageRoute(builder:(_)=>DriverDetailsPage(driver:Map<String,dynamic>.from(d),initialLocation:found==null?null:Map<String,dynamic>.from(found),distanceKm:distances[d['id'].toString()]??0.0)));
 }
 Future<void> callDriver(dynamic d)async{final phone=(d['phone']??d['phone_number']??d['mobile']??'').toString().trim();if(phone.isEmpty){if(mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('لا يوجد رقم هاتف محفوظ لهذا السائق')));return;}final uri=Uri(scheme:'tel',path:phone);if(await canLaunchUrl(uri)){await launchUrl(uri);}else if(mounted){ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('تعذر فتح تطبيق الهاتف')));}}
 bool locationIsFresh(dynamic l){final t=baghdadDateTime(l['recorded_at']);return t!=null&&baghdadNow().difference(t).inSeconds<120;}
 Widget home(){
  final active=drivers.where((d)=>d['active']==true).length;
  final online=locations.length;
  final total=distances.values.fold<double>(0,(a,b)=>a+b);
  Widget tile(String label,String value,IconData icon,Color color)=>Container(
   width:MediaQuery.of(context).size.width/2-23,padding:const EdgeInsets.all(13),
   decoration:BoxDecoration(color:color,borderRadius:BorderRadius.circular(18),boxShadow:[BoxShadow(color:color.withOpacity(.18),blurRadius:10,offset:const Offset(0,4))]),
   child:Column(crossAxisAlignment:CrossAxisAlignment.end,children:[
    Icon(icon,color:Colors.white,size:23),const SizedBox(height:9),
    Text(value,style:const TextStyle(color:Colors.white,fontSize:23,fontWeight:FontWeight.w900)),
    Text(label,textAlign:TextAlign.right,style:const TextStyle(color:Colors.white,fontSize:11,fontWeight:FontWeight.w600))
   ])
  );
  return RefreshIndicator(onRefresh:load,child:ListView(padding:const EdgeInsets.fromLTRB(14,12,14,18),children:[
   Container(padding:const EdgeInsets.all(18),decoration:BoxDecoration(gradient:const LinearGradient(begin:Alignment.topRight,end:Alignment.bottomLeft,colors:[Color(0xff06152f),Color(0xff123c70)]),borderRadius:BorderRadius.circular(23),border:Border.all(color:orange.withOpacity(.35))),child:Row(children:[
    Column(crossAxisAlignment:CrossAxisAlignment.end,children:[
     const Text('مرحباً بك',style:TextStyle(color:Colors.white,fontSize:24,fontWeight:FontWeight.w900)),
     Text('مرحباً، ${(Api.user?['fullName']??'المدير').toString()}',style:const TextStyle(color:Colors.white,fontWeight:FontWeight.bold)),
     const Text('لوحة التحكم الرئيسية',style:TextStyle(color:Colors.white70,fontSize:11))
    ]),const Spacer(),Container(width:54,height:54,decoration:BoxDecoration(color:orange,borderRadius:BorderRadius.circular(17)),child:const Icon(Icons.delivery_dining,color:navy,size:36))
   ])),
   const SizedBox(height:17),
   Row(children:[TextButton.icon(onPressed:()=>setState(()=>tab=1),icon:const Icon(Icons.arrow_back_ios,size:13),label:const Text('عرض الخريطة')),const Spacer(),Text('ملخص الأسطول اليوم',style:TextStyle(fontSize:17,fontWeight:FontWeight.bold,color:Theme.of(context).brightness==Brightness.dark?const Color(0xffe2e8f0):navy))]),
   GridView.count(shrinkWrap:true,physics:const NeverScrollableScrollPhysics(),crossAxisCount:2,mainAxisSpacing:9,crossAxisSpacing:9,childAspectRatio:1.65,children:[tile('الميدانيون النشطون',active.toString(),Icons.delivery_dining,const Color(0xff0868d9)),tile('إجمالي الميدانيين',drivers.length.toString(),Icons.groups,const Color(0xff07965b)),tile('مواقع مستلمة',online.toString(),Icons.location_on,orange),tile('مسافة اليوم',total.toStringAsFixed(1)+' كم',Icons.route,const Color(0xff6844c7))]),
   const SizedBox(height:20),
   Row(children:[TextButton(onPressed:()=>setState(()=>tab=2),child:const Text('إدارة الموظفين والسائقين')),const Spacer(),Text('الموظفون والسائقون على الطريق',style:TextStyle(fontSize:17,fontWeight:FontWeight.bold,color:Theme.of(context).brightness==Brightness.dark?const Color(0xffe2e8f0):navy))]),
   TextField(onChanged:(v)=>setState(()=>driverSearch=v),textAlign:TextAlign.right,decoration:InputDecoration(hintText:'ابحث عن سائق بالاسم',prefixIcon:const Icon(Icons.search),filled:true,fillColor:Theme.of(context).cardColor,border:OutlineInputBorder(borderRadius:BorderRadius.circular(14),borderSide:BorderSide.none))),
   const SizedBox(height:8),Wrap(spacing:8,children:[ChoiceChip(label:const Text('الكل'),selected:driverFilter=='all',onSelected:(_)=>setState(()=>driverFilter='all')),ChoiceChip(label:const Text('نشط'),selected:driverFilter=='active',onSelected:(_)=>setState(()=>driverFilter='active')),ChoiceChip(label:const Text('بدون تحديث'),selected:driverFilter=='stale',onSelected:(_)=>setState(()=>driverFilter='stale'))]),
   if(error!=null)Text(error!,style:const TextStyle(color:Colors.red)),
   ...drivers.where((d){final name=(d['full_name']??d['fullName']??'').toString().toLowerCase();final loc=locations.where((l)=>l['driver_id'].toString()==d['id'].toString()).toList();final fresh=d['active']==true&&loc.isNotEmpty&&locationIsFresh(loc.first);final q=driverSearch.trim().toLowerCase();return name.contains(q)&&(driverFilter=='all'||(driverFilter=='active'?d['active']==true&&fresh:!fresh));}).take(6).map((d){final loc=locations.where((l)=>l['driver_id'].toString()==d['id'].toString()).toList();return locationTile(loc.isNotEmpty?loc.first:{'driver_id':d['id'],'full_name':d['full_name']??d['fullName']});}),
    if(shiftRequests.isNotEmpty) ...[const SizedBox(height:18),const Text('طلبات الدوام بانتظار الموافقة',textAlign:TextAlign.right,style:TextStyle(fontSize:17,fontWeight:FontWeight.bold,color:navy)),...shiftRequests.map((r){final start=baghdadDateTime(r['requested_start_at']);final end=baghdadDateTime(r['requested_end_at']);final requestId=(r['id']??'').toString();final busy=reviewingShiftRequests.contains(requestId);return Card(color:Theme.of(context).colorScheme.surface,child:ListTile(title:Text((r['driver_name']??'سائق').toString(),textAlign:TextAlign.right),subtitle:Text(start==null||end==null?'وقت الدوام غير متاح':DateFormatHelper.dateTime(start)+' – '+DateFormatHelper.dateTime(end),textAlign:TextAlign.right),trailing:Wrap(spacing:2,children:[IconButton(tooltip:'رفض',onPressed:busy?null:()=>reviewShiftRequest(r,false),icon:const Icon(Icons.close,color:Colors.red)),IconButton(tooltip:'موافقة',onPressed:busy?null:()=>reviewShiftRequest(r,true),icon:const Icon(Icons.check_circle,color:Colors.green))])));})]
  ]));
 }
 Widget stat(String t,String v,IconData i,Color color)=>Container(padding:const EdgeInsets.all(14),decoration:BoxDecoration(color:Colors.white,borderRadius:BorderRadius.circular(17)),child:Column(crossAxisAlignment:CrossAxisAlignment.end,mainAxisAlignment:MainAxisAlignment.spaceBetween,children:[Icon(i,color:color,size:25),Text(v,style:const TextStyle(fontSize:23,fontWeight:FontWeight.w900,color:navy)),Text(t,style:const TextStyle(color:Colors.black54,fontSize:12))]));
 Widget empty(String t,String s)=>Container(padding:const EdgeInsets.all(22),decoration:BoxDecoration(color:Colors.white,borderRadius:BorderRadius.circular(16)),child:Column(children:[const Icon(Icons.location_searching,color:blue,size:36),Text(t,style:const TextStyle(fontWeight:FontWeight.bold)),Text(s,textAlign:TextAlign.center,style:const TextStyle(color:Colors.black54))]));
 Widget locationTile(dynamic l){final t=baghdadDateTime(l['recorded_at']);final dark=Theme.of(context).brightness==Brightness.dark;final ds=drivers.where((x)=>x['id'].toString()==(l['driver_id']??'').toString()).toList();final fresh=ds.isNotEmpty&&ds.first['active']==true&&locationIsFresh(l);final dot=fresh?Colors.green:(t==null?Colors.grey:Colors.deepOrange);return Card(color:dark?const Color(0xff1e293b):Colors.white,elevation:0,child:Padding(padding:const EdgeInsets.symmetric(vertical:4),child:Column(children:[ListTile(leading:CircleAvatar(backgroundColor:dark?const Color(0xff334155):const Color(0xffe8f0ff),child:Icon(Icons.delivery_dining,color:dark?Colors.white:blue)),title:Text((l['full_name']??l['fullName']??(ds.isNotEmpty?(ds.first['full_name']??ds.first['fullName']):null)??'سائق').toString(),textAlign:TextAlign.right,style:TextStyle(color:dark?Colors.white:Colors.black87,fontWeight:FontWeight.bold)),onTap:ds.isEmpty?null:()=>showDriverDetails(ds.first,location:l),subtitle:Text(t==null?'لم يصل تحديث بعد':'آخر تحديث '+TimeOfDay.fromDateTime(t).format(context),textAlign:TextAlign.right,style:TextStyle(color:dark?const Color(0xff94a3b8):Colors.black54)),trailing:Column(mainAxisAlignment:MainAxisAlignment.center,children:[Icon(Icons.circle,color:dot,size:10),const SizedBox(height:4),Text(fresh?'نشط':t==null?'بلا تحديث':'متأخر',style:TextStyle(fontSize:10,color:dot))])),Row(mainAxisAlignment:MainAxisAlignment.end,children:[TextButton.icon(onPressed:()=>setState(()=>{focusDriverId=(l['driver_id']??'').toString(),tab=1}),icon:const Icon(Icons.map_outlined,size:18),label:const Text('عرض على الخريطة')),TextButton.icon(onPressed:ds.isEmpty?null:()=>callDriver(ds.first),icon:const Icon(Icons.call,size:18),label:const Text('اتصال')),const SizedBox(width:8)])])));}
 Widget mapView(){
  final valid=locations.where((l)=>l['latitude'] is num&&l['longitude'] is num).toList();
  final stale=valid.where((l){final t=baghdadDateTime(l['recorded_at']);return t==null||baghdadNow().difference(t).inMinutes>=2;}).length;
  final fresh=valid.length-stale;
  final focused=valid.where((l)=>l['driver_id'].toString()==focusDriverId).toList();
  final mapCenter=focused.isNotEmpty?focused.first:(valid.isEmpty?null:valid.first);
  final center=mapCenter==null?const ml.Geographic(lon:44.3661,lat:33.3152):ml.Geographic(lon:(mapCenter['longitude'] as num).toDouble(),lat:(mapCenter['latitude'] as num).toDouble());
  final activeZones=zones.where((z)=>z['active']==true&&z['latitude'] is num&&z['longitude'] is num).toList();
  final hazards=roadReports.where((r)=>r['details'] is Map&&r['details']['latitude'] is num&&r['details']['longitude'] is num).toList();
  return Column(children:[
   Padding(padding:const EdgeInsets.fromLTRB(12,10,12,6),child:Row(children:[
    IconButton(tooltip:'فتح خريطة المدير بملء الشاشة',onPressed:()=>Navigator.push(context,MaterialPageRoute(builder:(_)=>const _ManagerFullMapPage())),icon:const Icon(Icons.fullscreen,color:navy)),
    const Spacer(),const Text('المتابعة المباشرة للموظفين والسائقين',style:TextStyle(fontSize:18,fontWeight:FontWeight.bold,color:navy))
   ])),
   Padding(padding:const EdgeInsets.symmetric(horizontal:10,vertical:4),child:Row(children:[
    Expanded(child:Container(padding:const EdgeInsets.all(10),decoration:BoxDecoration(color:Colors.white,borderRadius:BorderRadius.circular(12)),child:Column(children:[Text(fresh.toString(),style:const TextStyle(color:Colors.green,fontSize:20,fontWeight:FontWeight.bold)),const Text('موقع حديث',style:TextStyle(fontSize:11))]))),
    const SizedBox(width:8),
    Expanded(child:Container(padding:const EdgeInsets.all(10),decoration:BoxDecoration(color:Colors.white,borderRadius:BorderRadius.circular(12)),child:Column(children:[Text(stale.toString(),style:const TextStyle(color:Colors.deepOrange,fontSize:20,fontWeight:FontWeight.bold)),const Text('يحتاج تحديث',style:TextStyle(fontSize:11))]))),
    const SizedBox(width:8),
    Expanded(child:Container(padding:const EdgeInsets.all(10),decoration:BoxDecoration(color:Colors.white,borderRadius:BorderRadius.circular(12)),child:Column(children:[Text(valid.length.toString(),style:const TextStyle(color:blue,fontSize:20,fontWeight:FontWeight.bold)),const Text('على الخريطة',style:TextStyle(fontSize:11))])))
   ])),
   if(stale>0)Padding(padding:const EdgeInsets.symmetric(horizontal:10,vertical:4),child:Container(width:double.infinity,padding:const EdgeInsets.all(10),decoration:BoxDecoration(color:const Color(0xfffff1df),borderRadius:BorderRadius.circular(12)),child:Text('مساعد المتابعة: يوجد $stale موظفاً أو سائقاً لم يصل موقعه خلال آخر دقيقتين. تواصل معهم للتأكد من اتصال GPS.',textAlign:TextAlign.right,style:const TextStyle(color:Color(0xff8a4b00),fontSize:12)))),
   Expanded(child:ml.MapLibreMap(
    key:ValueKey(focusDriverId??'all-field-users'),
    options:ml.MapOptions(style:ml.MapStyle.url(trke1MapStyleUrl()),initCamera:ml.CameraUpdate.position(center:center,zoom:focusDriverId!=null?16:(valid.isEmpty?11:13)),movements:const ml.MapMovements(pitch:false)),
    layers:[
     if(activeZones.isNotEmpty)ml.PolygonLayer(polygons:activeZones.map(_trkeZonePolygon).toList(),color:ml.Literal<Color>(blue.withOpacity(.10)),outlineColor:const ml.Literal<Color>(blue)),
    ],
    children:[
     ml.WidgetLayer(markers:[
      ...hazards.map((r){final d=Map<String,dynamic>.from(r['details']);final category=(d['category']??'hazard').toString();final color=category=='congestion'?Colors.deepOrange:category=='accident'?Colors.red:Colors.amber.shade800;final icon=category=='congestion'?Icons.traffic:category=='accident'?Icons.car_crash:Icons.warning_amber_rounded;return ml.Marker(point:ml.Geographic(lon:(d['longitude'] as num).toDouble(),lat:(d['latitude'] as num).toDouble()),size:const Size.square(44),child:GestureDetector(onTap:()=>closeRoadReport(r),child:Icon(icon,color:color,size:34)));}),
      ...valid.map((l){
       final t=baghdadDateTime(l['recorded_at']);
       final ds=drivers.where((d)=>d['id'].toString()==l['driver_id'].toString()).toList();
       final old=t==null||baghdadNow().difference(t).inMinutes>=2||ds.isEmpty||ds.first['active']!=true;
       final name=(l['full_name']??l['fullName']??(ds.isNotEmpty?(ds.first['full_name']??ds.first['fullName']):null)??'مستخدم ميداني').toString();
       final heading=l['heading'] is num?(l['heading'] as num).toDouble():0.0;
       final isEmployee=(l['role']??(ds.isNotEmpty?ds.first['role']:''))=='employee';
       final accuracy=l['accuracy'] is num?(l['accuracy'] as num).toDouble():null;
       return ml.Marker(point:ml.Geographic(lon:(l['longitude'] as num).toDouble(),lat:(l['latitude'] as num).toDouble()),size:const Size(124,82),alignment:Alignment.bottomCenter,child:GestureDetector(onTap:(){if(ds.isNotEmpty)showDriverDetails(ds.first,location:l);},child:Column(mainAxisSize:MainAxisSize.min,children:[
        Container(padding:const EdgeInsets.symmetric(horizontal:7,vertical:4),decoration:BoxDecoration(color:navy,borderRadius:BorderRadius.circular(8)),child:Text(name,maxLines:1,overflow:TextOverflow.ellipsis,style:const TextStyle(color:Colors.white,fontSize:10,fontWeight:FontWeight.bold))),
        Container(width:48,height:48,decoration:BoxDecoration(color:old?Colors.deepOrange:orange,shape:BoxShape.circle,border:Border.all(color:Colors.white,width:3),boxShadow:[BoxShadow(color:Colors.black.withOpacity(.25),blurRadius:8,offset:const Offset(0,3))]),child:isEmployee?const Icon(Icons.person_pin_circle,color:Colors.white,size:40):Transform.rotate(angle:heading*math.pi/180,child:const TrkeBike3D())),
        if(accuracy!=null)Text('±${accuracy.toStringAsFixed(0)} م',style:const TextStyle(color:navy,fontSize:9,fontWeight:FontWeight.bold))
       ])));
      }),
     ]),
     const ml.SourceAttribution(),
    ],
   )),
   Padding(padding:const EdgeInsets.all(9),child:Text('تحديث تلقائي كل 5 ثوانٍ • وصول الموقع يعتمد على تشغيل GPS وتطبيق الميداني',style:const TextStyle(color:navy,fontSize:11)))
  ]);
 }
  Widget driverList() {
    final dark=Theme.of(context).brightness==Brightness.dark;
    final visible=drivers.where((d){
      final name=(d['full_name']??d['fullName']??'').toString().toLowerCase();
      final username=(d['username']??'').toString().toLowerCase();
      final q=driverSearch.trim().toLowerCase();
      final loc=locations.where((l)=>l['driver_id'].toString()==d['id'].toString()).toList();
      final fresh=loc.isNotEmpty&&locationIsFresh(loc.first);
      return (name.contains(q)||username.contains(q))&&(driverFilter=='all'||(driverFilter=='active'?d['active']==true&&fresh:!fresh));
    }).toList();
    return RefreshIndicator(onRefresh:load,child:ListView(padding:const EdgeInsets.all(14),children:[
      Text('إدارة السائقين (${drivers.length})',textAlign:TextAlign.right,style:TextStyle(fontSize:21,fontWeight:FontWeight.bold,color:dark?Colors.white:navy)),
      const SizedBox(height:10),
      TextField(onChanged:(v)=>setState(()=>driverSearch=v),textAlign:TextAlign.right,decoration:InputDecoration(hintText:'ابحث بالاسم أو اسم المستخدم',prefixIcon:const Icon(Icons.search),filled:true,fillColor:dark?const Color(0xff1e293b):Colors.white,border:OutlineInputBorder(borderRadius:BorderRadius.circular(14),borderSide:BorderSide.none))),
      const SizedBox(height:9),
      Wrap(spacing:8,children:[
        ChoiceChip(label:const Text('الكل'),selected:driverFilter=='all',onSelected:(_)=>setState(()=>driverFilter='all')),
        ChoiceChip(label:const Text('نشط'),selected:driverFilter=='active',onSelected:(_)=>setState(()=>driverFilter='active')),
        ChoiceChip(label:const Text('بدون تحديث'),selected:driverFilter=='stale',onSelected:(_)=>setState(()=>driverFilter='stale'))
      ]),
      const SizedBox(height:8),
      if(visible.isEmpty)empty('لا توجد نتائج','غيّر عبارة البحث أو عامل التصفية.'),
      ...visible.map((d){
        final loc=locations.where((l)=>l['driver_id'].toString()==d['id'].toString()).toList();
        final fresh=loc.isNotEmpty&&locationIsFresh(loc.first);
        final color=fresh?Colors.green:(loc.isEmpty?Colors.grey:Colors.deepOrange);
        final name=(d['full_name']??d['fullName']??'سائق').toString();
        return Card(color:dark?const Color(0xff1e293b):Colors.white,elevation:0,child:Column(children:[
          ListTile(onTap:()=>showDriverDetails(d,location:loc.isEmpty?null:loc.first),
            leading:PopupMenuButton(onSelected:(_)=>toggle(d),itemBuilder:(_)=>[PopupMenuItem(child:Text(d['active']==true?'تعطيل الحساب':'تفعيل الحساب'))]),
            title:Text(name,textAlign:TextAlign.right,style:TextStyle(fontWeight:FontWeight.bold,color:dark?Colors.white:navy)),
            subtitle:Text('@${d['username']??''}',textAlign:TextAlign.right,style:TextStyle(color:dark?Colors.white70:Colors.black54)),
            trailing:CircleAvatar(backgroundColor:dark?const Color(0xff334155):const Color(0xffe8f0ff),child:Icon(Icons.delivery_dining,color:dark?Colors.white:blue))),
          Padding(padding:const EdgeInsets.fromLTRB(12,0,12,10),child:Row(children:[
            Text((distances[d['id'].toString()]??0).toStringAsFixed(2)+' كم اليوم',style:const TextStyle(color:blue,fontWeight:FontWeight.bold)),
            const Spacer(),Icon(Icons.circle,size:9,color:color),const SizedBox(width:5),
            Text(fresh?'متصل وموقع حديث':loc.isEmpty?'لم يصل تحديث':'تحديث قديم',style:TextStyle(color:color,fontSize:11)),
            IconButton(tooltip:'تفاصيل السائق',onPressed:()=>showDriverDetails(d,location:loc.isEmpty?null:loc.first),icon:const Icon(Icons.analytics_outlined,color:blue)),
            IconButton(tooltip:'تحديد وقت الدوام',onPressed:()=>scheduleShift(d),icon:const Icon(Icons.schedule,color:orange)),
            IconButton(tooltip:'محادثة مع السائق',onPressed:()=>Navigator.push(context,MaterialPageRoute(builder:(_)=>ChatPage(otherId:d['id'],otherName:name))),icon:const Icon(Icons.chat_bubble_outline,color:blue)),
            IconButton(tooltip:'إرسال تنبيه للسائق',onPressed:()=>sendDriverWarning(d),icon:const Icon(Icons.notification_important,color:Colors.deepOrange))
          ]))
        ]));
      })
    ]));
  }

 Widget reports(){
  final total=reportRows.fold<double>(0,(a,b)=>a+((b['distanceKm'] as num?)?.toDouble()??0));
  return ListView(padding:const EdgeInsets.all(16),children:[
   Row(children:[IconButton(onPressed:loadReports,icon:const Icon(Icons.refresh,color:blue)),const Spacer(),const Text('التقرير اليومي لكل موظف وسائق',textAlign:TextAlign.right,style:TextStyle(fontSize:21,fontWeight:FontWeight.bold,color:navy))]),
   const SizedBox(height:8),
   Card(color:Theme.of(context).colorScheme.surface,elevation:0,child:Padding(padding:const EdgeInsets.all(14),child:Row(children:[Expanded(child:Text(reportDate,textAlign:TextAlign.right,style:const TextStyle(fontWeight:FontWeight.bold,color:navy))),FilledButton.icon(onPressed:pickReportDate,icon:const Icon(Icons.calendar_month),label:const Text('اختيار اليوم'))]))),
   const SizedBox(height:10),
   Container(padding:const EdgeInsets.all(18),decoration:BoxDecoration(gradient:const LinearGradient(colors:[navy,Color(0xff164a87)]),borderRadius:BorderRadius.circular(18)),child:Row(children:[const Icon(Icons.route,color:orange,size:38),const Spacer(),Column(crossAxisAlignment:CrossAxisAlignment.end,children:[const Text('إجمالي مسافة الأسطول',style:TextStyle(color:Colors.white70)),Text(total.toStringAsFixed(2)+' كم',style:const TextStyle(color:Colors.white,fontSize:27,fontWeight:FontWeight.w900)),Text('تقارير محمّلة: ${reportRows.length}',style:const TextStyle(color:Colors.white70))])])),
   const SizedBox(height:14),
   if(reportLoading)const Center(child:Padding(padding:EdgeInsets.all(25),child:CircularProgressIndicator()))
   else if(reportError!=null)Container(padding:const EdgeInsets.all(14),decoration:BoxDecoration(color:const Color(0xffffe8e8),borderRadius:BorderRadius.circular(14)),child:Text(reportError!,textAlign:TextAlign.right,style:const TextStyle(color:Colors.red)))
   else if(reportRows.isEmpty)empty('لا توجد بيانات لهذا اليوم','ستظهر تقارير السائقين عند وصول نقاط GPS خلال اليوم المحدد.')
   else ...reportRows.map((r)=>dailyDriverCard(r))
  ]);
 }
 Widget dailyDriverCard(Map<String,dynamic> r){
  final km=(r['distanceKm'] as num? ??0).toDouble(),stops=(r['stopCount'] as num? ??0).toInt(),stopMin=(r['stopMinutes'] as num? ??0).toInt(),shiftMin=(r['shiftMinutes'] as num? ??0).toInt(),points=(r['points'] as num? ??0).toInt();
  final active=r['driver']?['active']==true;
  return Card(color:Theme.of(context).colorScheme.surface,elevation:0,margin:const EdgeInsets.only(bottom:12),shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(18)),child:Padding(padding:const EdgeInsets.all(15),child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
   Row(children:[CircleAvatar(backgroundColor:active?const Color(0xffe7f7ee):const Color(0xffffe8e8),child:Icon(Icons.delivery_dining,color:active?Colors.green:Colors.red)),const Spacer(),Column(crossAxisAlignment:CrossAxisAlignment.end,children:[Text((r['driver']?['full_name']??'سائق').toString(),style:const TextStyle(fontSize:17,fontWeight:FontWeight.bold,color:navy)),Text('@${r['driver']?['username']??''}',style:const TextStyle(color:Colors.black54,fontSize:12))])]),
   const SizedBox(height:12),
   GridView.count(shrinkWrap:true,physics:const NeverScrollableScrollPhysics(),crossAxisCount:2,mainAxisSpacing:8,crossAxisSpacing:8,childAspectRatio:1.8,children:[
    reportMetric('المسافة',km.toStringAsFixed(2)+' كم',Icons.route,blue),
    reportMetric('مدة التوقف',formatMinutes(stopMin),Icons.pause_circle_filled,orange),
    reportMetric('مدة الدوام',formatMinutes(shiftMin),Icons.work_history,Colors.green),
    reportMetric('عدد التوقفات',stops.toString(),Icons.location_off,Colors.deepPurple),
    reportMetric('نقاط GPS',points.toString(),Icons.my_location,Colors.teal),
    reportMetric('عدد الشفتات',(r['shiftCount']??0).toString(),Icons.event_available,Colors.indigo),
   ]),
   const SizedBox(height:8),
   if(r['firstLocationAt']!=null)Text('أول تسجيل: ${formatReportTime(r['firstLocationAt'])}',textAlign:TextAlign.right,style:const TextStyle(color:Colors.teal,fontSize:12)),
   if(r['lastLocationAt']!=null)Text('آخر تسجيل: ${formatReportTime(r['lastLocationAt'])}',textAlign:TextAlign.right,style:const TextStyle(color:Colors.teal,fontSize:12)),
   if(r['lastLocation']!=null)Text('آخر إحداثيات: ${(r['lastLocation']['latitude'] as num).toStringAsFixed(5)}, ${(r['lastLocation']['longitude'] as num).toStringAsFixed(5)}',textAlign:TextAlign.right,style:const TextStyle(color:Colors.black54,fontSize:11)),
   const SizedBox(height:6),const Text('التوقفات تقديرية وتعتمد على استمرار وصول GPS وثبات الموقع 5 دقائق أو أكثر.',textAlign:TextAlign.right,style:TextStyle(color:Colors.black45,fontSize:10))
  ])));
 }
 Widget reportMetric(String label,String value,IconData icon,Color color)=>Container(padding:const EdgeInsets.all(10),decoration:BoxDecoration(color:color.withOpacity(.09),borderRadius:BorderRadius.circular(13),border:Border.all(color:color.withOpacity(.22))),child:Column(crossAxisAlignment:CrossAxisAlignment.end,mainAxisAlignment:MainAxisAlignment.center,children:[Icon(icon,color:color,size:20),const Spacer(),Text(value,style:TextStyle(color:color,fontWeight:FontWeight.w900,fontSize:17)),Text(label,style:const TextStyle(color:Colors.black54,fontSize:11))]));
 String formatMinutes(int n)=>n>=60?'${n~/60} س ${n%60} د':'$n دقيقة';
 String formatReportTime(dynamic value){final d=baghdadDateTime(value);return d==null?'--':DateFormatHelper.time(d);}
 Future<void> pickReportDate()async{final picked=await showDatePicker(context:context,initialDate:DateTime.tryParse(reportDate)??baghdadNow(),firstDate:baghdadNow().subtract(const Duration(days:365)),lastDate:baghdadNow());if(picked==null||!mounted)return;setState(()=>reportDate='${picked.year.toString().padLeft(4,'0')}-${picked.month.toString().padLeft(2,'0')}-${picked.day.toString().padLeft(2,'0')}');await loadReports();}

}


class DriverDetailsPage extends StatefulWidget{
 const DriverDetailsPage({super.key,required this.driver,this.initialLocation,required this.distanceKm});
 final Map<String,dynamic> driver;
 final Map<String,dynamic>? initialLocation;
 final double distanceKm;
 @override State<DriverDetailsPage> createState()=>_DriverDetailsPageState();
}
class _DriverDetailsPageState extends State<DriverDetailsPage>{
 static final Map<String,Map<String,dynamic>> roadCache={};
 ml.MapController? mapController;
 Timer? refreshTimer,statsTimer;
 Map<String,dynamic>? location;
 double speedKmh=0,distanceKm=0;
 bool hasSpeedSample=false;
 DateTime? stationarySince,shiftStart;
 String roadLabel='جارٍ فحص نوع الطريق...';
 bool roadLoading=false;
 @override void initState(){super.initState();location=widget.initialLocation;distanceKm=widget.distanceKm;shiftStart=_getShiftStart(widget.driver);_updateRoad();_refreshStats();refreshTimer=Timer.periodic(const Duration(seconds:5),(_)=>_refreshLocation());statsTimer=Timer.periodic(const Duration(seconds:30),(_)=>_refreshStats());}
 DateTime? _getShiftStart(Map<String,dynamic> d){final s=d['current_shift']??d['shift'];final raw=d['shift_start_at']??d['shiftStartAt']??d['start_at']??(s is Map?(s['start_at']??s['startAt']):null);return baghdadDateTime(raw);}
 @override void dispose(){refreshTimer?.cancel();statsTimer?.cancel();super.dispose();}
 double? n(dynamic v)=>v is num?v.toDouble():double.tryParse((v??'').toString());
 DateTime? stamp(Map<String,dynamic>? v)=>baghdadDateTime(v?['recorded_at']??v?['recordedAt']);
 void applyLocation(Map<String,dynamic> next){
  final old=location,oldTime=stamp(location),newTime=stamp(next);
  final a=n(old?['latitude']),b=n(old?['longitude']),x=n(next['latitude']),y=n(next['longitude']);
  final same=old!=null&&a!=null&&b!=null&&x!=null&&y!=null&&Geolocator.distanceBetween(a,b,x,y)<15;
  var speed=n(next['speed_kmh']??next['speed'])??0;
  if(n(next['speed_kmh']??next['speed'])!=null)hasSpeedSample=true;
  if(old!=null&&a!=null&&b!=null&&x!=null&&y!=null&&oldTime!=null&&newTime!=null&&newTime.isAfter(oldTime)){speed=Geolocator.distanceBetween(a,b,x,y)/newTime.difference(oldTime).inMilliseconds*3600;hasSpeedSample=true;}
  if(speed<1&&same){stationarySince??=DateTime.now();}else{stationarySince=null;}
  speedKmh=speed.clamp(0,160).toDouble();
  location=next;
  if(mounted)setState((){});
  if(x!=null&&y!=null&&(a==null||b==null||Geolocator.distanceBetween(a,b,x,y)>30)){mapController?.moveCamera(ml.CameraUpdate.position(center:ml.Geographic(lon:y,lat:x),zoom:16));_updateRoad();}
 }
 Future<void> _refreshLocation()async{try{final r=await Api.call('GET','/locations/latest');final rows=List<dynamic>.from(r['locations']??[]);final found=rows.where((v)=>v['driver_id'].toString()==widget.driver['id'].toString()).toList();if(found.isNotEmpty){final next=Map<String,dynamic>.from(found.first);if(next.toString()!=location.toString())applyLocation(next);}}catch(_){}}
 Future<void> _refreshStats()async{try{final r=await Api.call('GET','/drivers/${widget.driver['id']}/shifts/current');final s=r['shift'];if(s is Map){final start=baghdadDateTime(s['started_at']??s['start_at']);if(start!=null&&mounted)setState(()=>shiftStart=start);}final d=await Api.call('GET','/drivers/${widget.driver['id']}/distance-today');if(mounted&&d['distanceKm'] is num)setState(()=>distanceKm=(d['distanceKm'] as num).toDouble());}catch(_){}}
 Future<void> _updateRoad()async{
  final lat=n(location?['latitude']),lng=n(location?['longitude']);
  if(lat==null||lng==null){if(mounted)setState(()=>roadLabel='لا تتوفر إحداثيات لفحص الطريق');return;}
  final key='${lat.toStringAsFixed(3)},${lng.toStringAsFixed(3)}';
  final cached=roadCache[key];
  if(cached!=null&&DateTime.now().difference(DateTime.parse(cached['at'] as String))<const Duration(minutes:30)){if(mounted)setState(()=>roadLabel=cached['label'] as String);return;}
  if(mounted)setState(()=>roadLoading=true);
  try{
   final query='[out:json][timeout:10];way(around:45,$lat,$lng)[highway];out tags;';
   final uri=Uri.https('overpass-api.de','/api/interpreter',{'data':query});
   final response=await http.get(uri,headers:{'User-Agent':'TRKE1/1.0'}).timeout(const Duration(seconds:12));
   if(response.statusCode!=200)throw Exception('Overpass unavailable');
   final data=jsonDecode(response.body) as Map<String,dynamic>;
   var label='لم يُعثر على بيانات طريق قريبة';
   for(final e in List<dynamic>.from(data['elements']??[])){
    final tags=e['tags'] as Map<String,dynamic>? ?? {};
    final surface=(tags['surface']??'').toString().toLowerCase(),highway=(tags['highway']??'').toString().toLowerCase();
    if(['unpaved','dirt','gravel','track'].contains(surface)||highway=='track'){label='طريق ترابي';break;}
    if(highway.isNotEmpty){final main=['motorway','trunk','primary','secondary'].contains(highway);label='${main?'شارع رئيسي':'شارع فرعي'} • ${tags['name']??_roadType(highway)}';}
   }
   roadCache[key]={'label':label,'at':DateTime.now().toIso8601String()};
   if(mounted)setState(()=>roadLabel=label);
  }catch(_){if(mounted)setState(()=>roadLabel='تعذر تحديد نوع الطريق حالياً');}
  finally{if(mounted)setState(()=>roadLoading=false);}
 }
 String _roadType(String h)=>switch(h){'motorway'=>'طريق سريع','trunk'=>'طريق رئيسي','primary'=>'شارع رئيسي','secondary'=>'شارع ثانوي','tertiary'=>'شارع محلي','residential'=>'شارع سكني','service'=>'طريق خدمة',_=>'طريق'};
 String _traffic(){if(!hasSpeedSample)return 'بانتظار تحديثات GPS كافية';if(speedKmh>20)return 'سير سلس';if(speedKmh>=2&&speedKmh<=15)return 'في ازدحام — تقدير حسب السرعة';if(speedKmh<1&&stationarySince!=null&&DateTime.now().difference(stationarySince!)>=const Duration(minutes:5))return 'متوقف / قد يكون الطريق مسدوداً';if(speedKmh<1)return 'متوقف مؤقتاً';return 'حركة بطيئة أو متوسطة';}
 Color _trafficColor(){final s=_traffic();if(s=='سير سلس')return Colors.green;if(s.startsWith('في ازدحام'))return Colors.deepOrange;if(s.startsWith('متوقف /'))return Colors.red;return Colors.blueGrey;}
 String _elapsed(){if(shiftStart==null)return 'وقت بداية الشفت غير متاح';final d=baghdadNow().difference(shiftStart!);if(d.isNegative)return 'لم يبدأ الشفت بعد';final h=d.inHours,m=d.inMinutes.remainder(60);if(h==1)return 'ساعة و $m دقيقة';if(h>1)return '$h ساعات و $m دقيقة';return '$m دقيقة';}
 Widget metric(String title,String value,IconData icon){final dark=Theme.of(context).brightness==Brightness.dark;return Container(padding:const EdgeInsets.all(13),decoration:BoxDecoration(color:dark?const Color(0xff1e293b):Colors.white,borderRadius:BorderRadius.circular(16)),child:Column(children:[Icon(icon,color:blue,size:22),const SizedBox(height:5),Text(value,textAlign:TextAlign.center,style:TextStyle(fontSize:16,fontWeight:FontWeight.bold,color:dark?Colors.white:navy)),Text(title,style:TextStyle(fontSize:11,color:dark?Colors.white70:Colors.black54))]));}
 @override Widget build(BuildContext context){
  final lat=n(location?['latitude']),lng=n(location?['longitude']),center=lat!=null&&lng!=null?LatLng(lat,lng):const LatLng(33.3152,44.3661);
  final dark=Theme.of(context).brightness==Brightness.dark,trafficColor=_trafficColor(),name=(widget.driver['full_name']??widget.driver['fullName']??'سائق').toString();
  return Scaffold(appBar:AppBar(title:Text('تفاصيل $name'),actions:[IconButton(onPressed:_refreshLocation,icon:const Icon(Icons.refresh))]),body:ListView(padding:const EdgeInsets.all(14),children:[
   SizedBox(height:270,child:ClipRRect(borderRadius:BorderRadius.circular(18),child:ml.MapLibreMap(options:ml.MapOptions(style:ml.MapStyle.url(trke1MapStyleUrl()),initCamera:ml.CameraUpdate.position(center:ml.Geographic(lon:center.longitude,lat:center.latitude),zoom:lat==null?11:16)),onMapCreated:(c){mapController=c;if(lat!=null&&lng!=null)c.moveCamera(ml.CameraUpdate.position(center:ml.Geographic(lon:lng,lat:lat),zoom:16));},children:[if(lat!=null&&lng!=null)ml.WidgetLayer(markers:[ml.Marker(point:ml.Geographic(lon:lng,lat:lat),size:const Size(62,68),alignment:Alignment.bottomCenter,child:widget.driver['role']=='employee'?const Icon(Icons.person_pin_circle,color:blue,size:42):const TrkeBike3D())]),const ml.SourceAttribution()]))),
   const SizedBox(height:12),
   GridView.count(shrinkWrap:true,physics:const NeverScrollableScrollPhysics(),crossAxisCount:2,mainAxisSpacing:8,crossAxisSpacing:8,childAspectRatio:1.8,children:[metric('السرعة الحالية',hasSpeedSample?speedKmh.toStringAsFixed(1)+' كم/س':'--',Icons.speed),metric('المسافة اليوم',distanceKm.toStringAsFixed(2)+' كم',Icons.route),metric('الوقت المنقضي من الدوام',_elapsed(),Icons.work_history),metric('آخر تحديث',stamp(location)?.toString().substring(11,16)??'--',Icons.update)]),
   const SizedBox(height:12),
   Card(color:dark?const Color(0xff1e293b):Colors.white,child:ListTile(leading:Icon(speedKmh>20?Icons.check_circle:speedKmh>=2?Icons.traffic:Icons.pause_circle_filled,color:trafficColor),title:Text(_traffic(),textAlign:TextAlign.right,style:TextStyle(color:trafficColor,fontWeight:FontWeight.bold)),subtitle:const Text('مؤشر تقديري من تغيّر نقاط GPS، وليس بيانات مرور مباشرة',textAlign:TextAlign.right))),
   Card(color:dark?const Color(0xff1e293b):Colors.white,child:ListTile(leading:Icon(roadLabel=='طريق ترابي'?Icons.terrain:Icons.alt_route,color:roadLabel=='طريق ترابي'?Colors.deepOrange:blue),title:Text(roadLabel,textAlign:TextAlign.right,style:TextStyle(color:dark?Colors.white:navy,fontWeight:FontWeight.bold)),subtitle:Text('OpenStreetMap / Overpass المجاني',textAlign:TextAlign.right,style:TextStyle(color:dark?Colors.white70:Colors.black54)),trailing:roadLoading?const SizedBox(width:18,height:18,child:CircularProgressIndicator(strokeWidth:2)):null)),
   if(lat!=null&&lng!=null)Text('الإحداثيات: ${lat.toStringAsFixed(5)}, ${lng.toStringAsFixed(5)}',textAlign:TextAlign.center,style:TextStyle(color:dark?Colors.white60:Colors.black54,fontSize:11))
  ]));
 }
}


class _ManagerFullMapPage extends StatefulWidget {
 const _ManagerFullMapPage({super.key});
 @override State<_ManagerFullMapPage> createState()=>_ManagerFullMapPageState();
}

class TrkeBike3D extends StatelessWidget{
 const TrkeBike3D({super.key});
 @override Widget build(BuildContext context)=>const SizedBox(width:54,height:62,child:CustomPaint(painter:_TrkeBike3DPainter()));
}
class _TrkeBike3DPainter extends CustomPainter{
 const _TrkeBike3DPainter();
 @override void paint(Canvas canvas,Size size){
  canvas.save();
  canvas.scale(size.width/100,size.height/120);
  final shadow=Paint()..color=Colors.black.withOpacity(.22)..maskFilter=const MaskFilter.blur(BlurStyle.normal,5);
  final tire=Paint()..color=const Color(0xff17212d);
  final rubber=Paint()..color=const Color(0xff354252);
  final metal=Paint()..color=const Color(0xffb9c6d5);
  final dark=Paint()..color=const Color(0xff10243d);
  final body=Paint()..shader=const LinearGradient(begin:Alignment.topLeft,end:Alignment.bottomRight,colors:[Color(0xff7dd3fc),Color(0xff1764b7),Color(0xff082b59)]).createShader(const Rect.fromLTWH(18,35,64,55));
  final box=Paint()..shader=const LinearGradient(begin:Alignment.topLeft,end:Alignment.bottomRight,colors:[Color(0xffffc56a),Color(0xffe66b13),Color(0xff963a0a)]).createShader(const Rect.fromLTWH(28,23,44,28));
  final light=Paint()..color=const Color(0xfffff4c2);
  canvas.drawRRect(RRect.fromRectAndRadius(const Rect.fromLTWH(34,13,32,94),const Radius.circular(15)),shadow);
  for(final y in [5.0,91.0]){
   canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromLTWH(38,y,24,27),const Radius.circular(11)),tire);
   canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromLTWH(43,y+4,14,19),const Radius.circular(7)),rubber);
   canvas.drawCircle(Offset(50,y+13.5),5,metal);
   canvas.drawCircle(Offset(50,y+13.5),2,dark);
  }
  canvas.drawRRect(RRect.fromRectAndRadius(const Rect.fromLTWH(27,25,46,27),const Radius.circular(7)),box);
  canvas.drawRRect(RRect.fromRectAndRadius(const Rect.fromLTWH(32,29,36,17),const Radius.circular(4)),dark);
  canvas.drawRRect(RRect.fromRectAndRadius(const Rect.fromLTWH(36,31,28,3),const Radius.circular(2)),Paint()..color=const Color(0xffffdf9b));
  canvas.drawRRect(RRect.fromRectAndRadius(const Rect.fromLTWH(33,49,34,40),const Radius.circular(15)),body);
  canvas.drawRRect(RRect.fromRectAndRadius(const Rect.fromLTWH(39,55,22,29),const Radius.circular(10)),dark);
  canvas.drawRRect(RRect.fromRectAndRadius(const Rect.fromLTWH(43,57,14,24),const Radius.circular(7)),Paint()..color=const Color(0xff263b55));
  canvas.drawPath(ui.Path()..moveTo(34,57)..quadraticBezierTo(17,68,34,83)..lineTo(39,77)..lineTo(39,62)..close(),body);
  canvas.drawPath(ui.Path()..moveTo(66,57)..quadraticBezierTo(83,68,66,83)..lineTo(61,77)..lineTo(61,62)..close(),body);
  final handle=Paint()..color=const Color(0xffcbd5e1)..strokeWidth=5..strokeCap=StrokeCap.round;
  canvas.drawLine(const Offset(37,52),const Offset(20,43),handle);
  canvas.drawLine(const Offset(63,52),const Offset(80,43),handle);
  canvas.drawCircle(const Offset(20,43),4,tire);canvas.drawCircle(const Offset(80,43),4,tire);
  canvas.drawRRect(RRect.fromRectAndRadius(const Rect.fromLTWH(43,5,14,8),const Radius.circular(5)),light);
  canvas.drawRRect(RRect.fromRectAndRadius(const Rect.fromLTWH(45,4,10,4),const Radius.circular(2)),Paint()..color=Colors.white);
  canvas.drawCircle(const Offset(50,89),4,Paint()..color=const Color(0xffef4444));
  canvas.restore();
 }
 @override bool shouldRepaint(covariant _TrkeBike3DPainter oldDelegate)=>false;
}

class _ManagerFullMapPageState extends State<_ManagerFullMapPage>{
 ml.MapController? mapController;
 List<dynamic> drivers=[],locations=[],zones=[],reports=[],trafficIncidents=[];
 Timer? timer;io.Socket? socket;bool loading=false,ready=false;
 @override void initState(){
  super.initState();
  refresh();
  timer=Timer.periodic(const Duration(seconds:30),(_)=>refresh());
  socket=io.io(apiBase,io.OptionBuilder().setTransports(['websocket']).setAuth({'token':Api.token}).disableAutoConnect().build());
  socket!.on('driver:location',(v){
   if(!mounted||v is! Map)return;
   final row={'driver_id':v['driverId'],'full_name':v['fullName'],'latitude':v['latitude'],'longitude':v['longitude'],'accuracy':v['accuracy'],'speed_kmh':v['speed'],'heading':v['heading'],'recorded_at':v['recordedAt']};
   final index=locations.indexWhere((x)=>x['driver_id'].toString()==v['driverId'].toString());
   setState(()=>index<0?locations=[...locations,row]:locations[index]=row);
  });
  socket!.connect();
 }
 @override void dispose(){timer?.cancel();socket?.dispose();super.dispose();}
 Future<void> _openDriverHistory(dynamic driver)async{
  try{
   final now=baghdadNow();
   final date='${now.year.toString().padLeft(4,'0')}-${now.month.toString().padLeft(2,'0')}-${now.day.toString().padLeft(2,'0')}';
   final result=await Api.call('GET','/drivers/${driver['id']}/route-history?date=$date');
   final rows=List<dynamic>.from(result['points']??[]);
   final points=rows.where((p)=>p['latitude'] is num&&p['longitude'] is num).map((p)=>LatLng((p['latitude'] as num).toDouble(),(p['longitude'] as num).toDouble())).toList();
   if(!mounted)return;
   if(points.isEmpty){ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('لا توجد نقاط مسجلة لهذا المستخدم اليوم.')));return;}
   await Navigator.push(context,MaterialPageRoute(builder:(_)=>DriverRouteReplayPage(driverName:(driver['full_name']??driver['fullName']??'المستخدم').toString(),date:date,points:points,isEmployee:driver['role']=='employee')));
  }catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تعذر تحميل سجل الحركة: ${e.toString().replaceFirst('Exception: ','')}')));}
 }
 Future<void> refresh()async{
  if(loading)return;loading=true;
  try{
   final r=await Future.wait([Api.call('GET','/drivers'),Api.call('GET','/locations/latest'),Api.call('GET','/zones')]);
   List<dynamic> road=[],incidents=[];
   try{final rr=await Api.call('GET','/road-reports');road=List<dynamic>.from(rr['reports']??[]);}catch(_){}
   try{final tr=await Api.call('GET','/traffic/incidents');incidents=List<dynamic>.from(tr['features']??[]);}catch(_){}
   if(!mounted)return;
   setState(()=>{drivers=List<dynamic>.from(r[0]['drivers']??[]),locations=List<dynamic>.from(r[1]['locations']??[]),zones=List<dynamic>.from(r[2]['zones']??[]),reports=road,trafficIncidents=incidents});
  }catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تعذر تحديث الخريطة: '+e.toString().replaceFirst('Exception: ',''))));}
  finally{loading=false;}
 }
 Future<void> closeReport(dynamic r)async{try{await Api.call('PATCH','/road-reports/'+r['id'].toString()+'/close',{'reason':'manager_review'});await refresh();}catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(e.toString())));}}
 ml.Feature<ml.Polygon> _zonePolygon(dynamic z){
  final lat=(z['latitude'] as num).toDouble(),lon=(z['longitude'] as num).toDouble();
  final radius=((z['radius_m'] as num?)?.toDouble()??100).clamp(10,50000);
  final latScale=radius/111320.0;
  final lonScale=radius/(111320.0*math.cos(lat*math.pi/180).abs().clamp(.01,1));
  final ring=List<ml.Geographic>.generate(40,(i){final a=2*math.pi*i/40;return ml.Geographic(lon:lon+math.cos(a)*lonScale,lat:lat+math.sin(a)*latScale);});
  ring.add(ring.first);
  return ml.Feature<ml.Polygon>(geometry:ml.Polygon.from([ring]));
 }
 ml.Geographic _geo(dynamic lat,dynamic lon)=>ml.Geographic(lon:(lon as num).toDouble(),lat:(lat as num).toDouble());
 void _move(double zoom){
  final valid=locations.where((l)=>l['latitude'] is num&&l['longitude'] is num).toList();
  final center=valid.isEmpty?const ml.Geographic(lon:44.3661,lat:33.3152):_geo(valid.first['latitude'],valid.first['longitude']);
  mapController?.moveCamera(ml.CameraUpdate.position(center:center,zoom:zoom));
 }
 @override Widget build(BuildContext context){
  final valid=locations.where((l)=>l['latitude'] is num&&l['longitude'] is num).toList();
  final center=valid.isEmpty?const ml.Geographic(lon:44.3661,lat:33.3152):_geo(valid.first['latitude'],valid.first['longitude']);
  final hazards=reports.where((r)=>r['details'] is Map&&r['details']['latitude'] is num&&r['details']['longitude'] is num).toList();
  final activeZones=zones.where((z)=>z['active']==true&&z['latitude'] is num&&z['longitude'] is num).toList();
  final external=trafficIncidents.where((f)=>f is Map&&f['geometry'] is Map&&f['geometry']['type']=='Point'&&f['geometry']['coordinates'] is List&&f['geometry']['coordinates'].length>=2).toList();
  return Scaffold(appBar:AppBar(title:const Text('خريطة المدير — ملء الشاشة'),actions:[IconButton(onPressed:refresh,icon:const Icon(Icons.refresh))]),body:Stack(children:[
   ml.MapLibreMap(
    options:ml.MapOptions(style:ml.MapStyle.url(trke1MapStyleUrl()),initCamera:ml.CameraUpdate.position(center:center,zoom:valid.isEmpty?11:13),movements:const ml.MapMovements(pitch:false)),
    onMapCreated:(c){mapController=c;ready=true;},
    layers:[
     if(activeZones.isNotEmpty)ml.PolygonLayer(polygons:activeZones.map(_zonePolygon).toList(),color:ml.Literal<Color>(blue.withOpacity(.10)),outlineColor:const ml.Literal<Color>(blue)),
    ],
    children:[
     ml.WidgetLayer(markers:[
      ...hazards.map((r){final d=Map<String,dynamic>.from(r['details']);final c=(d['category']??'').toString();final ic=switch(c){'congestion'=>Icons.traffic,'accident'=>Icons.car_crash,'closed_road'=>Icons.do_not_disturb_on,'pothole'=>Icons.warning_amber_rounded,'speed_bump'=>Icons.speed,'damaged_road'=>Icons.construction,'obstacle'=>Icons.block,_=>Icons.report_problem};return ml.Marker(point:_geo(d['latitude'],d['longitude']),size:const Size.square(48),alignment:Alignment.center,child:GestureDetector(onTap:()=>closeReport(r),child:Icon(ic,color:c=='accident'?Colors.red:c=='congestion'?Colors.deepOrange:Colors.amber.shade800,size:34)));}),
      ...external.map((f){final c=List<dynamic>.from(f['geometry']['coordinates']);final props=f['properties'] is Map?Map<String,dynamic>.from(f['properties']):<String,dynamic>{};return ml.Marker(point:_geo(c[1],c[0]),size:const Size.square(46),child:Tooltip(message:(props['title']??props['description']??'حادث أو إغلاق من المصدر الخارجي').toString(),child:const Icon(Icons.warning_amber_rounded,color:Colors.red,size:34)));}),
      ...valid.map((l){
       final ds=drivers.where((d)=>d['id'].toString()==l['driver_id'].toString()).toList();
       final name=(l['full_name']??l['fullName']??(ds.isEmpty?'موظف':ds.first['full_name']??ds.first['fullName'])??'موظف').toString();
       final t=baghdadDateTime(l['recorded_at']);final old=t==null||baghdadNow().difference(t).inMinutes>=2;
       final heading=(l['heading'] is num?(l['heading'] as num).toDouble():0.0);
       final isEmployee=(l['role']??(ds.isNotEmpty?ds.first['role']:''))=='employee';
       final acc=(l['accuracy'] is num?(l['accuracy'] as num).toDouble():null);
       return ml.Marker(point:_geo(l['latitude'],l['longitude']),size:const Size(122,78),alignment:Alignment.bottomCenter,child:GestureDetector(onTap:()=>_openDriverHistory(ds.isEmpty?{'id':l['driver_id'],'full_name':name,'role':l['role']}:ds.first),child:Column(mainAxisSize:MainAxisSize.min,children:[
        Container(padding:const EdgeInsets.symmetric(horizontal:7,vertical:3),decoration:BoxDecoration(color:navy,borderRadius:BorderRadius.circular(8)),child:Text(name,maxLines:1,overflow:TextOverflow.ellipsis,style:const TextStyle(color:Colors.white,fontWeight:FontWeight.bold,fontSize:10))),
        Container(width:50,height:50,decoration:BoxDecoration(gradient:LinearGradient(colors:old?[Colors.deepOrange.shade300,Colors.deepOrange.shade900]:[const Color(0xffffd166),orange]),shape:BoxShape.circle,border:Border.all(color:Colors.white,width:3),boxShadow:[BoxShadow(color:Colors.black.withOpacity(.28),blurRadius:8,offset:const Offset(0,3))]),child:isEmployee?const Icon(Icons.person_pin_circle,color:Colors.white,size:40):Transform.rotate(angle:heading*math.pi/180,child:const TrkeBike3D())),
        if(acc!=null)Text('±${acc.toStringAsFixed(0)} م',style:const TextStyle(fontSize:9,color:navy,fontWeight:FontWeight.bold))
       ])));
      }),
     ]),
     const ml.SourceAttribution(),
    ],
   ),
   Positioned(top:10,left:10,right:10,child:Container(padding:const EdgeInsets.all(11),decoration:BoxDecoration(color:navy.withOpacity(.94),borderRadius:BorderRadius.circular(14)),child:Text('${drivers.length} موظف وسائق • ${valid.length} موقع • ${hazards.length+external.length} بلاغ وحادث',style:const TextStyle(color:Colors.white,fontWeight:FontWeight.bold)))),
   Positioned(left:10,bottom:12,child:Column(children:[
    FloatingActionButton.small(heroTag:'manager-full-map-plus',onPressed:()=>_move(15),backgroundColor:Colors.white,foregroundColor:navy,child:const Icon(Icons.add)),
    const SizedBox(height:6),
    FloatingActionButton.small(heroTag:'manager-full-map-minus',onPressed:()=>_move(11),backgroundColor:Colors.white,foregroundColor:navy,child:const Icon(Icons.remove)),
    const SizedBox(height:6),
    FloatingActionButton.small(heroTag:'manager-full-map-locate',onPressed:()=>_move(13),backgroundColor:Colors.white,foregroundColor:navy,child:const Icon(Icons.my_location))
   ])),
   Positioned(bottom:12,right:12,child:FloatingActionButton.small(heroTag:'manager-full-map-refresh',onPressed:refresh,backgroundColor:orange,foregroundColor:navy,child:const Icon(Icons.refresh)))
  ]));
 }
}


class DriverRouteReplayPage extends StatefulWidget{
 const DriverRouteReplayPage({super.key,required this.driverName,required this.date,required this.points,this.isEmployee=false});
 final String driverName,date;final List<LatLng> points;final bool isEmployee;
 @override State<DriverRouteReplayPage> createState()=>_DriverRouteReplayPageState();
}
class _DriverRouteReplayPageState extends State<DriverRouteReplayPage>{
 ml.MapController? controller;
 Timer? timer;int index=0;bool playing=false,ready=false;
 @override void dispose(){timer?.cancel();super.dispose();}
 void _fitRoute(){
  if(!ready||controller==null||widget.points.isEmpty)return;
  final lats=widget.points.map((p)=>p.latitude),lons=widget.points.map((p)=>p.longitude);
  final south=lats.reduce((a,b)=>a<b?a:b),north=lats.reduce((a,b)=>a>b?a:b),west=lons.reduce((a,b)=>a<b?a:b),east=lons.reduce((a,b)=>a>b?a:b);
  controller!.moveCamera(ml.CameraUpdate.bounds(ml.GeoBox(west:west-.001,south:south-.001,east:east+.001,north:north+.001),padding:const EdgeInsets.all(36)));
 }
 void _moveToCurrent(){
  final p=widget.points[index];
  controller?.moveCamera(ml.CameraUpdate.position(center:ml.Geographic(lon:p.longitude,lat:p.latitude),zoom:16));
 }
 void togglePlayback(){
  if(playing){timer?.cancel();setState(()=>playing=false);return;}
  if(index>=widget.points.length-1)setState(()=>index=0);
  setState(()=>playing=true);
  timer=Timer.periodic(const Duration(milliseconds:450),(_){
   if(!mounted)return;
   if(index>=widget.points.length-1){timer?.cancel();setState(()=>playing=false);return;}
   setState(()=>index++);
   _moveToCurrent();
  });
 }
 @override Widget build(BuildContext context){
  final visible=widget.points.take(index+1).map((p)=>ml.Geographic(lon:p.longitude,lat:p.latitude)).toList();
  final current=widget.points[index],start=widget.points.first,end=widget.points.last;
  return Scaffold(
   appBar:AppBar(title:Column(crossAxisAlignment:CrossAxisAlignment.end,mainAxisSize:MainAxisSize.min,children:[Text('سجل حركة ${widget.driverName}'),Text(widget.date,style:const TextStyle(fontSize:12))])),
   body:Column(children:[
    Expanded(child:ml.MapLibreMap(
     options:ml.MapOptions(style:ml.MapStyle.url(trke1MapStyleUrl()),initCamera:ml.CameraUpdate.position(center:ml.Geographic(lon:start.longitude,lat:start.latitude),zoom:15),movements:const ml.MapMovements(pitch:false)),
     onMapCreated:(c){controller=c;ready=true;_fitRoute();},
     layers:[if(visible.length>1)ml.PolylineLayer(polylines:[ml.Feature<ml.LineString>(geometry:ml.LineString.from(visible))],color:const ml.Literal<Color>(blue),width:const ml.Literal<double>(5))],
     children:[
      ml.WidgetLayer(markers:[
       ml.Marker(point:ml.Geographic(lon:start.longitude,lat:start.latitude),size:const Size.square(38),child:const Icon(Icons.trip_origin,color:Colors.green,size:30)),
       ml.Marker(point:ml.Geographic(lon:end.longitude,lat:end.latitude),size:const Size.square(38),child:const Icon(Icons.flag_circle,color:Colors.red,size:32)),
       ml.Marker(point:ml.Geographic(lon:current.longitude,lat:current.latitude),size:const Size(54,58),child:Container(decoration:BoxDecoration(color:orange,shape:BoxShape.circle,border:Border.all(color:Colors.white,width:3),boxShadow:[BoxShadow(color:Colors.black.withOpacity(.25),blurRadius:7)]),child:widget.isEmployee?const Icon(Icons.person_pin_circle,color:Colors.white,size:42):const TrkeBike3D()))
      ]),
      const ml.SourceAttribution(),
     ],
    )),
    Container(padding:const EdgeInsets.fromLTRB(16,12,16,20),decoration:BoxDecoration(color:Theme.of(context).cardColor,borderRadius:const BorderRadius.vertical(top:Radius.circular(20)),boxShadow:[BoxShadow(color:Colors.black.withOpacity(.08),blurRadius:12)]),child:Column(children:[
     Row(children:[Text('بداية المسار',style:TextStyle(color:Colors.green.shade700,fontWeight:FontWeight.bold)),const Spacer(),Text('${index+1} / ${widget.points.length}',style:const TextStyle(fontWeight:FontWeight.bold)),const Spacer(),const Text('نهاية المسار',style:TextStyle(color:Colors.red,fontWeight:FontWeight.bold))]),
     Slider(value:index.toDouble(),min:0,max:math.max(1,widget.points.length-1).toDouble(),onChanged:(v){timer?.cancel();setState(()=>{index=v.round(),playing=false});_moveToCurrent();}),
     Row(children:[IconButton.filled(onPressed:togglePlayback,icon:Icon(playing?Icons.pause:Icons.play_arrow)),const SizedBox(width:10),Expanded(child:Text(playing?'تتم إعادة تشغيل حركة السائق':'حرّك المؤشر لمراجعة المسار',textAlign:TextAlign.right)),Text('${(index/math.max(1,widget.points.length-1)*100).round()}%')])
    ]))
   ])
  );
 }
}


class _DriverFullMapPage extends StatefulWidget {
 const _DriverFullMapPage({required this.current,required this.heading,required this.reports,required this.onReport,required this.onConfirm});
 final Position? current;
 final double heading;
 final List<dynamic> reports;
 final Future<void> Function(String) onReport;
 final Future<void> Function(dynamic) onConfirm;
 @override State<_DriverFullMapPage> createState()=>_DriverFullMapPageState();
}
class _DriverFullMapPageState extends State<_DriverFullMapPage>{
 ml.MapController? mapController;
 Position? position,previousPosition;
 final List<LatLng> routePoints=[];
 Timer? positionTimer,reportTimer,trafficTimer;
 List<dynamic> reports=[],trafficIncidents=[];
 bool ready=false;
 double heading=0;
 @override void initState(){
  super.initState();
  position=widget.current;heading=widget.heading;reports=List<dynamic>.from(widget.reports);
  positionTimer=Timer.periodic(const Duration(seconds:4),(_)=>_refreshPosition());
  reportTimer=Timer.periodic(const Duration(seconds:8),(_)=>_refreshReports());
  trafficTimer=Timer.periodic(const Duration(seconds:60),(_)=>_refreshTraffic());
  _refreshTraffic();
 }
 Future<void> _refreshPosition()async{
  try{
   final p=await Geolocator.getCurrentPosition(locationSettings:const LocationSettings(accuracy:LocationAccuracy.high,timeLimit:Duration(seconds:3)));
   if(!mounted)return;
   if(previousPosition!=null&&Geolocator.distanceBetween(previousPosition!.latitude,previousPosition!.longitude,p.latitude,p.longitude)>2){
    final lat1=previousPosition!.latitude*math.pi/180,lat2=p.latitude*math.pi/180;
    final dLon=(p.longitude-previousPosition!.longitude)*math.pi/180;
    final y=math.sin(dLon)*math.cos(lat2);
    final x=math.cos(lat1)*math.sin(lat2)-math.sin(lat1)*math.cos(lat2)*math.cos(dLon);
    heading=(math.atan2(y,x)*180/math.pi+360)%360;
   }
   if(position!=null&&Geolocator.distanceBetween(position!.latitude,position!.longitude,p.latitude,p.longitude)>2){
    routePoints.add(LatLng(position!.latitude,position!.longitude));
    routePoints.add(LatLng(p.latitude,p.longitude));
    if(routePoints.length>400)routePoints.removeRange(0,routePoints.length-400);
   }else if(routePoints.isEmpty){routePoints.add(LatLng(p.latitude,p.longitude));}
   previousPosition=position;
   setState(()=>position=p);
   mapController?.moveCamera(ml.CameraUpdate.position(center:ml.Geographic(lon:p.longitude,lat:p.latitude),zoom:17));
  }catch(_){
   try{final p=await Geolocator.getLastKnownPosition();if(p!=null&&mounted)setState(()=>position=p);}catch(__){}
  }
 }
 Future<void> _refreshReports()async{
  try{final r=await Api.call('GET','/road-reports');if(mounted)setState(()=>reports=List<dynamic>.from(r['reports']??[]));}catch(_){}
 }
 Future<void> _refreshTraffic()async{
  try{final r=await Api.call('GET','/traffic/incidents');if(mounted)setState(()=>trafficIncidents=List<dynamic>.from(r['features']??[]));}catch(_){}
 }
 @override void dispose(){positionTimer?.cancel();reportTimer?.cancel();trafficTimer?.cancel();super.dispose();}
 IconData _icon(String c)=>switch(c){'pothole'=>Icons.warning_amber_rounded,'speed_bump'=>Icons.speed,'damaged_road'=>Icons.construction,'obstacle'=>Icons.block,'congestion'=>Icons.traffic,'accident'=>Icons.car_crash,'closed_road'=>Icons.do_not_disturb_on,_=>Icons.report_problem};
 Color _color(String c)=>switch(c){'congestion'=>Colors.deepOrange,'accident'=>Colors.red,'closed_road'=>Colors.purple,'obstacle'=>Colors.brown,'damaged_road'=>Colors.deepOrangeAccent,_=>Colors.amber.shade800};
 ml.Geographic _geo(double lat,double lon)=>ml.Geographic(lon:lon,lat:lat);
 @override Widget build(BuildContext context){
  final center=position==null?const ml.Geographic(lon:44.3661,lat:33.3152):_geo(position!.latitude,position!.longitude);
  final valid=reports.where((r)=>r['details'] is Map&&r['details']['latitude'] is num&&r['details']['longitude'] is num).toList();
  final external=trafficIncidents.where((f)=>f is Map&&f['geometry'] is Map&&f['geometry']['type']=='Point'&&f['geometry']['coordinates'] is List&&f['geometry']['coordinates'].length>=2).toList();
  final route=routePoints.map((p)=>ml.Geographic(lon:p.longitude,lat:p.latitude)).toList();
  return Scaffold(
   appBar:AppBar(title:const Text('الملاحة والخريطة المباشرة'),actions:[IconButton(tooltip:'موقعي',onPressed:()=>_refreshPosition(),icon:const Icon(Icons.my_location))]),
   body:Stack(children:[
    ml.MapLibreMap(
     options:ml.MapOptions(style:ml.MapStyle.url(trke1MapStyleUrl()),initCamera:ml.CameraUpdate.position(center:center,zoom:position==null?11:17),movements:const ml.MapMovements(pitch:false)),
     onMapCreated:(c){mapController=c;ready=true;},
     layers:[
      if(route.length>1)ml.PolylineLayer(polylines:[ml.Feature<ml.LineString>(geometry:ml.LineString.from(route))],color:const ml.Literal<Color>(blue),width:const ml.Literal<double>(5)),
     ],
     children:[
      ml.WidgetLayer(markers:[
       if(position!=null)ml.Marker(point:center,size:const Size(88,90),alignment:Alignment.bottomCenter,child:Column(mainAxisSize:MainAxisSize.min,children:[
        (Api.user?['role']=='employee'?const Icon(Icons.person_pin_circle,color:Colors.white,size:42):Transform.rotate(angle:heading*math.pi/180,child:const TrkeBike3D())),
        Container(padding:const EdgeInsets.symmetric(horizontal:7,vertical:3),decoration:BoxDecoration(color:navy,borderRadius:BorderRadius.circular(8)),child:const Text('موقعي الآن',style:TextStyle(color:Colors.white,fontWeight:FontWeight.bold,fontSize:11)))
       ])),
       ...valid.map((r){final d=Map<String,dynamic>.from(r['details']);final c=(d['category']??'').toString();return ml.Marker(point:_geo((d['latitude'] as num).toDouble(),(d['longitude'] as num).toDouble()),size:const Size.square(50),child:GestureDetector(onTap:()=>widget.onConfirm(r),child:Container(decoration:BoxDecoration(color:Colors.white,borderRadius:BorderRadius.circular(25),boxShadow:[const BoxShadow(color:Colors.black26,blurRadius:5)]),child:Icon(_icon(c),color:_color(c),size:32))));}),
       ...external.map((f){final coords=List<dynamic>.from(f['geometry']['coordinates']);final props=f['properties'] is Map?Map<String,dynamic>.from(f['properties']):<String,dynamic>{};return ml.Marker(point:_geo((coords[1] as num).toDouble(),(coords[0] as num).toDouble()),size:const Size.square(46),child:Tooltip(message:(props['title']??props['description']??'حادث أو إغلاق من المصدر الخارجي').toString(),child:const Icon(Icons.warning_amber_rounded,color:Colors.red,size:34)));}),
      ]),
      const ml.SourceAttribution(),
     ],
    ),
    Positioned(top:10,left:10,right:10,child:Container(padding:const EdgeInsets.symmetric(horizontal:14,vertical:11),decoration:BoxDecoration(color:navy.withOpacity(.94),borderRadius:BorderRadius.circular(15)),child:Row(children:[
     const Icon(Icons.navigation,color:Colors.white),const SizedBox(width:9),Expanded(child:Text(position==null?'بانتظار تحديد موقعك':'الموقع المباشر • ${valid.length+external.length} بلاغ وحادث',style:const TextStyle(color:Colors.white,fontWeight:FontWeight.bold))),
     Text(position==null?'--':position!.speed.isFinite?'${(position!.speed*3.6).clamp(0,220).toStringAsFixed(0)} كم/س':'--',style:const TextStyle(color:Colors.white,fontWeight:FontWeight.bold))
    ]))),
    Positioned(right:10,top:92,child:Column(children:[
     FloatingActionButton.small(heroTag:'driver-fullmap-plus',onPressed:()=>mapController?.moveCamera(ml.CameraUpdate.position(center:center,zoom:18)),backgroundColor:Colors.white,foregroundColor:navy,child:const Icon(Icons.add)),
     const SizedBox(height:6),
     FloatingActionButton.small(heroTag:'driver-fullmap-minus',onPressed:()=>mapController?.moveCamera(ml.CameraUpdate.position(center:center,zoom:15)),backgroundColor:Colors.white,foregroundColor:navy,child:const Icon(Icons.remove)),
     const SizedBox(height:6),
     FloatingActionButton.small(heroTag:'driver-fullmap-locate',onPressed:()=>_refreshPosition(),backgroundColor:Colors.white,foregroundColor:navy,child:const Icon(Icons.my_location))
    ])),
    Positioned(left:12,bottom:12,child:Material(color:Colors.white.withOpacity(.97),shape:const CircleBorder(),elevation:6,child:PopupMenuButton<String>(tooltip:'بلاغات وتحذيرات الطريق',icon:const Padding(padding:EdgeInsets.all(10),child:Icon(Icons.warning_amber_rounded,color:Colors.deepOrange,size:30)),onSelected:(kind)async{await widget.onReport(kind);await _refreshReports();},itemBuilder:(_)=>const <PopupMenuEntry<String>>[
     PopupMenuItem(value:'congestion',child:ListTile(dense:true, leading:Icon(Icons.traffic,color:Colors.deepOrange),title:Text('ازدحام مروري'))),
     PopupMenuItem(value:'accident',child:ListTile(dense:true, leading:Icon(Icons.car_crash,color:Colors.red),title:Text('حادث مروري'))),
     PopupMenuItem(value:'pothole',child:ListTile(dense:true, leading:Icon(Icons.warning_amber_rounded,color:Colors.orange),title:Text('حفرة في الطريق'))),
     PopupMenuItem(value:'speed_bump',child:ListTile(dense:true, leading:Icon(Icons.speed,color:Colors.orange),title:Text('مطب غير معلّم'))),
     PopupMenuItem(value:'damaged_road',child:ListTile(dense:true, leading:Icon(Icons.construction,color:Colors.brown),title:Text('طريق متضرر'))),
     PopupMenuItem(value:'obstacle',child:ListTile(dense:true, leading:Icon(Icons.block,color:Colors.deepOrange),title:Text('عائق على الطريق'))),
     PopupMenuItem(value:'closed_road',child:ListTile(dense:true, leading:Icon(Icons.do_not_disturb_on,color:Colors.red),title:Text('طريق مغلق'))),
    ])))
   ])
  );
 }
}


class AutomationPage extends StatelessWidget {
 const AutomationPage({super.key,required this.drivers});
 final List<dynamic> drivers;
 @override Widget build(BuildContext context){
  return Scaffold(
   appBar:AppBar(title:const Text('الأتمتة — بطاقات الموظفين')),
   body:drivers.isEmpty
    ? const Center(child:Text('لا يوجد موظفون'))
    : ListView.separated(
      padding:const EdgeInsets.all(12),
      itemCount:drivers.length,
      separatorBuilder:(_,__)=>const SizedBox(height:6),
      itemBuilder:(context,index){
       final d=Map<String,dynamic>.from(drivers[index] as Map);
       final name=(d['full_name']??d['fullName']??'موظف').toString();
       return Card(child:ListTile(
        leading:const CircleAvatar(backgroundColor:Color(0xfffff0df),child:Icon(Icons.badge_outlined,color:orange)),
        title:Text(name,textAlign:TextAlign.right,style:const TextStyle(fontWeight:FontWeight.bold)),
        subtitle:const Text('فتح البطاقة الوطنية وبطاقة السكن',textAlign:TextAlign.right),
        trailing:const Icon(Icons.chevron_left),
        onTap:()=>Navigator.push(context,MaterialPageRoute(builder:(_)=>EmployeeDocumentsPage(driver:d))),
       ));
      },
     ),
  );
 }
}

class EmployeeDocumentsPage extends StatefulWidget {
 const EmployeeDocumentsPage({super.key,required this.driver});
 final Map<String,dynamic> driver;
 @override State<EmployeeDocumentsPage> createState()=>_EmployeeDocumentsPageState();
}
class _EmployeeDocumentsPageState extends State<EmployeeDocumentsPage>{
 Map<String,dynamic> documents={};
 bool loading=true;
 final Map<String,Map<String,String>> slots={
  'national_front':{'title':'البطاقة الوطنية — الوجه الأمامي','group':'البطاقة الوطنية'},
  'national_back':{'title':'البطاقة الوطنية — الوجه الخلفي','group':'البطاقة الوطنية'},
  'residence_front':{'title':'بطاقة السكن — الوجه الأمامي','group':'بطاقة السكن'},
  'residence_back':{'title':'بطاقة السكن — الوجه الخلفي','group':'بطاقة السكن'},
 };
 String get driverId=>(widget.driver['id']??'').toString();
 String get driverName=>(widget.driver['full_name']??widget.driver['fullName']??'موظف').toString();
 @override void initState(){super.initState();refresh();}
 Future<void> refresh()async{
  if(mounted)setState(()=>loading=true);
  try{
   final r=await Api.call('GET','/manager/drivers/$driverId/documents');
   if(mounted)setState(()=>documents=Map<String,dynamic>.from(r['documents']??{}));
  }catch(e){
   if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(e.toString().replaceFirst('Exception: ',''))));
  }finally{if(mounted)setState(()=>loading=false);}
 }
 Future<void> upload(String slot)async{
  try{
   final picked=await ImagePicker().pickImage(source:ImageSource.gallery,imageQuality:90);
   if(picked==null)return;
   final bytes=await picked.readAsBytes();
   if(bytes.length>10*1024*1024){if(mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('حجم الصورة يتجاوز 10 ميغابايت')));return;}
   final ext=picked.name.toLowerCase().split('.').last;
   final contentType=ext=='png'?'image/png':(ext=='webp'?'image/webp':'image/jpeg');
   final signed=await Api.call('POST','/manager/drivers/$driverId/documents/presign',{'slot':slot,'contentType':contentType,'size':bytes.length});
   final response=await http.put(Uri.parse(signed['uploadUrl'].toString()),headers:{'Content-Type':contentType},body:bytes).timeout(const Duration(seconds:60));
   if(response.statusCode<200||response.statusCode>=300)throw Exception('تعذر رفع الصورة إلى التخزين الخاص');
   await refresh();
   if(mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('تم حفظ صورة البطاقة بشكل خاص')));
  }catch(e){
   if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(e.toString().replaceFirst('Exception: ',''))));
  }
 }
 void preview(String url){
  showDialog(context:context,builder:(ctx)=>Dialog(
   insetPadding:const EdgeInsets.all(12),
   child:Stack(children:[
    InteractiveViewer(minScale:0.7,maxScale:5,child:Image.network(apiBase+url,headers:Api.headers,fit:BoxFit.contain,width:double.infinity)),
    Positioned(top:4,left:4,child:IconButton(onPressed:()=>Navigator.pop(ctx),icon:const Icon(Icons.close,color:Colors.white),style:IconButton.styleFrom(backgroundColor:Colors.black54))),
   ]),
  ));
 }
 @override Widget build(BuildContext context){
  final dark=Theme.of(context).brightness==Brightness.dark;
  return Scaffold(
   appBar:AppBar(title:const Text('ملف الموظف')),
   body:loading&&documents.isEmpty
    ? const Center(child:CircularProgressIndicator())
    : ListView(padding:const EdgeInsets.all(14),children:[
      Container(padding:const EdgeInsets.all(16),decoration:BoxDecoration(color:dark?const Color(0xff1e293b):const Color(0xffedf3fc),borderRadius:BorderRadius.circular(18)),child:Row(children:[
       const CircleAvatar(backgroundColor:Color(0xfffff0df),child:Icon(Icons.person,color:orange)),
       const SizedBox(width:10),Expanded(child:Text(driverName,textAlign:TextAlign.right,style:TextStyle(fontSize:19,fontWeight:FontWeight.bold,color:Theme.of(context).colorScheme.onSurface))),
      ])),
      const SizedBox(height:16),
      for(final group in ['البطاقة الوطنية','بطاقة السكن'])...[
       Padding(padding:const EdgeInsets.symmetric(vertical:8),child:Text(group,textAlign:TextAlign.right,style:const TextStyle(fontSize:17,fontWeight:FontWeight.bold,color:blue))),
       for(final slot in slots.entries.where((e)=>e.value['group']==group))
        Card(
         clipBehavior:Clip.antiAlias,
         child:Padding(padding:const EdgeInsets.all(12),child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
          Text(slot.value['title']!,textAlign:TextAlign.right,style:const TextStyle(fontWeight:FontWeight.bold)),
          const SizedBox(height:10),
          GestureDetector(
           onTap:documents[slot.key] is Map && (documents[slot.key]['url']??'').toString().isNotEmpty?()=>preview(documents[slot.key]['url'].toString()):null,
           child:Container(height:170,decoration:BoxDecoration(color:dark?const Color(0xff111827):const Color(0xfff1f4f8),borderRadius:BorderRadius.circular(12)),clipBehavior:Clip.antiAlias,
            child:documents[slot.key] is Map && (documents[slot.key]['url']??'').toString().isNotEmpty
             ? Image.network(apiBase+documents[slot.key]['url'].toString(),headers:Api.headers,fit:BoxFit.contain,loadingBuilder:(c,w,p)=>p==null?w:const Center(child:CircularProgressIndicator()),errorBuilder:(_,__,___)=>const Center(child:Icon(Icons.broken_image_outlined,size:38,color:Colors.grey)))
             : const Center(child:Column(mainAxisSize:MainAxisSize.min,children:[Icon(Icons.add_photo_alternate_outlined,size:38,color:Colors.grey),SizedBox(height:6),Text('لم تتم إضافة الصورة بعد',style:TextStyle(color:Colors.grey))])),
           ),
          ),
          const SizedBox(height:10),
          OutlinedButton.icon(onPressed:()=>upload(slot.key),icon:const Icon(Icons.upload_file),label:Text(documents[slot.key] is Map?'استبدال الصورة':'إضافة الصورة')),
         ])),
        ),
      ],
      const SizedBox(height:8),
      const Row(children:[Icon(Icons.lock_outline,color:Colors.green,size:18),SizedBox(width:6),Expanded(child:Text('هذه الصور خاصة بحساب المدير ولا تظهر للموظفين. روابط العرض مؤقتة.',style:TextStyle(fontSize:12,color:Colors.grey),textAlign:TextAlign.right))]),
     ]),
  );
 }
}

class AIManagerPage extends StatefulWidget {
 const AIManagerPage({super.key});
 @override State<AIManagerPage> createState()=>_AIManagerPageState();
}
class _AIManagerPageState extends State<AIManagerPage> {
 List<dynamic> scores=[],zones=[],recommendations=[],jobs=[],events=[];
 bool loading=true,busy=false;
 String? error;
 final title=TextEditingController(),jobLat=TextEditingController(),jobLng=TextEditingController();
 final zoneName=TextEditingController(),zoneLat=TextEditingController(),zoneLng=TextEditingController(),zoneRadius=TextEditingController(text:'1000');
 String? selectedDriver;
 @override void initState(){super.initState();refresh();}
 @override void dispose(){title.dispose();jobLat.dispose();jobLng.dispose();zoneName.dispose();zoneLat.dispose();zoneLng.dispose();zoneRadius.dispose();super.dispose();}
 Future<void> refresh()async{
  if(mounted)setState(()=>loading=true);
  try{
   final r=await Future.wait([Api.call('GET','/analytics/performance'),Api.call('GET','/zones'),Api.call('GET','/dispatch/jobs'),Api.call('GET','/geofence/events')]);
   if(!mounted)return;
   setState(()=>{scores=List<dynamic>.from(r[0]['drivers']),zones=List<dynamic>.from(r[1]['zones']),jobs=List<dynamic>.from(r[2]['jobs']),events=List<dynamic>.from(r[3]['events']),error=null});
  }catch(e){if(mounted)setState(()=>error=e.toString().replaceFirst('Exception: ',''));}
  finally{if(mounted)setState(()=>loading=false);}
 }
 Future<void> recommend()async{
  final lat=double.tryParse(jobLat.text.trim()),lng=double.tryParse(jobLng.text.trim());
  if(lat==null||lng==null){ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('أدخل إحداثيات موقع الطلب أولاً')));return;}
  setState(()=>busy=true);
  try{final r=await Api.call('GET','/dispatch/recommend?latitude=$lat&longitude=$lng');setState(()=>{recommendations=List<dynamic>.from(r['drivers']),selectedDriver=r['drivers'].isNotEmpty?r['drivers'][0]['id'].toString():null});}
  catch(e){ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(e.toString().replaceFirst('Exception: ',''))));}
  finally{if(mounted)setState(()=>busy=false);}
 }
 Future<void> createJob()async{
  final lat=double.tryParse(jobLat.text.trim()),lng=double.tryParse(jobLng.text.trim());
  if(title.text.trim().isEmpty||lat==null||lng==null||selectedDriver==null){ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('أدخل اسم الطلب وموقعه واختر سائقاً مقترحاً')));return;}
  setState(()=>busy=true);
  try{await Api.call('POST','/dispatch/jobs',{'title':title.text.trim(),'latitude':lat,'longitude':lng,'driverId':int.parse(selectedDriver!)});title.clear();setState(()=>recommendations=[]);await refresh();if(mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('تم إنشاء الطلب وإسناده للسائق')));}
  catch(e){ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(e.toString().replaceFirst('Exception: ',''))));}
  finally{if(mounted)setState(()=>busy=false);}
 }
 Future<void> createZone()async{
  final lat=double.tryParse(zoneLat.text.trim()),lng=double.tryParse(zoneLng.text.trim()),radius=int.tryParse(zoneRadius.text.trim());
  if(zoneName.text.trim().isEmpty||lat==null||lng==null||radius==null){ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('أدخل اسم المنطقة وإحداثياتها ونصف القطر')));return;}
  setState(()=>busy=true);
  try{await Api.call('POST','/zones',{'name':zoneName.text.trim(),'latitude':lat,'longitude':lng,'radiusM':radius});zoneName.clear();await refresh();if(mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('تمت إضافة المنطقة الجغرافية')));}
  catch(e){ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(e.toString().replaceFirst('Exception: ',''))));}
  finally{if(mounted)setState(()=>busy=false);}
 }
 Future<void> toggleZone(dynamic z)async{try{await Api.call('PATCH','/zones/${z['id']}',{'active':z['active']!=true});await refresh();}catch(e){ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(e.toString())));}}
 Future<void> completeJob(dynamic j)async{try{await Api.call('PATCH','/dispatch/jobs/${j['id']}/complete',{});await refresh();}catch(e){ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(e.toString().replaceFirst('Exception: ',''))));}}
 Widget field(TextEditingController c,String label,{TextInputType type=TextInputType.text})=>Padding(padding:const EdgeInsets.symmetric(vertical:4),child:TextField(controller:c,keyboardType:type,textAlign:TextAlign.right,decoration:InputDecoration(labelText:label,filled:true,fillColor:pale,border:OutlineInputBorder(borderRadius:BorderRadius.circular(12),borderSide:BorderSide.none))));
 Widget section(String title,IconData icon,List<Widget> children)=>Card(color:Theme.of(context).colorScheme.surface,elevation:0,margin:const EdgeInsets.only(bottom:12),shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(18)),child:Padding(padding:const EdgeInsets.all(14),child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[Row(children:[Icon(icon,color:orange),const Spacer(),Text(title,style:const TextStyle(fontSize:17,fontWeight:FontWeight.bold,color:navy))]),const Divider(),...children])));
 @override Widget build(BuildContext context)=>RefreshIndicator(onRefresh:refresh,child:ListView(padding:const EdgeInsets.all(14),children:[
  Row(children:[IconButton(onPressed:refresh,icon:const Icon(Icons.refresh,color:blue)),const Spacer(),const Text('الذكاء التشغيلي',style:TextStyle(fontSize:21,fontWeight:FontWeight.bold,color:navy))]),
  if(loading)const LinearProgressIndicator(),
  if(error!=null)Text(error!,textAlign:TextAlign.right,style:const TextStyle(color:Colors.red)),
  section('تقييم أداء السائقين',Icons.insights,[
   const Text('مؤشر يومي مبني على المسافة وانتظام GPS ومدة الدوام؛ للمساعدة في المتابعة وليس حكماً على جودة القيادة.',textAlign:TextAlign.right,style:TextStyle(color:Colors.black54,fontSize:12)),
   if(scores.isEmpty)const Padding(padding:EdgeInsets.all(12),child:Text('لا توجد بيانات تقييم بعد',textAlign:TextAlign.right))
   else ...scores.map((d)=>ListTile(contentPadding:EdgeInsets.zero,leading:CircleAvatar(backgroundColor:blue.withOpacity(.1),child:Text('${d['score']}')),title:Text((d['full_name']??'سائق').toString(),textAlign:TextAlign.right),subtitle:Text('${d['grade']} • ${d['distance_km']} كم • ${d['gps_points']} تحديث GPS • ${(d['shift_minutes'] as num).round()} دقيقة دوام',textAlign:TextAlign.right,style:const TextStyle(fontSize:11)),trailing:Icon(Icons.star,color:(d['score'] as num)>=70?Colors.green:orange)))
  ]),
  section('التوزيع الذكي للطلبات',Icons.alt_route,[
   field(title,'اسم الطلب / رقم الطلب'),
   Row(children:[Expanded(child:field(jobLng,'خط الطول',type:TextInputType.number)),const SizedBox(width:8),Expanded(child:field(jobLat,'خط العرض',type:TextInputType.number))]),
   FilledButton.icon(onPressed:busy?null:recommend,icon:const Icon(Icons.auto_awesome),label:const Text('اقتراح أفضل سائق')),
   if(recommendations.isNotEmpty)...[
    const SizedBox(height:8),...recommendations.map((d)=>RadioListTile<String>(value:d['id'].toString(),groupValue:selectedDriver,title:Text((d['full_name']??'سائق').toString(),textAlign:TextAlign.right),subtitle:Text('المسافة ${d['distance_km']} كم • طلبات مفتوحة ${d['open_jobs']} • ملاءمة ${d['recommendation_score']}%',textAlign:TextAlign.right,style:const TextStyle(fontSize:11)),onChanged:(v)=>setState(()=>selectedDriver=v))),
    FilledButton(onPressed:busy?null:createJob,child:const Text('تأكيد إسناد الطلب'))
   ],
   if(recommendations.isEmpty)const Text('أدخل موقع الطلب ثم اطلب الاقتراح. يعتمد الترتيب على قرب السائق وحمله الحالي، مع اشتراط دوام نشط وموقع حديث.',textAlign:TextAlign.right,style:TextStyle(color:Colors.black54,fontSize:12)),
   const Divider(),const Text('الطلبات المسندة حديثاً',textAlign:TextAlign.right,style:TextStyle(fontWeight:FontWeight.bold,color:navy)),
   ...jobs.take(8).map((j)=>ListTile(dense:true,title:Text((j['title']??'طلب').toString(),textAlign:TextAlign.right),subtitle:Text((j['driver_name']??'غير مسند').toString()+' • '+(j['status']=='completed'?'مكتمل':'قيد التوصيل'),textAlign:TextAlign.right),trailing:j['status']=='assigned'?IconButton(tooltip:'تأكيد اكتمال الطلب',onPressed:()=>completeJob(j),icon:const Icon(Icons.check_circle_outline,color:Colors.green)):const Icon(Icons.check_circle,color:Colors.green)))
  ]),
  section('المناطق الجغرافية',Icons.radar,[
   const Text('أضف نطاقاً دائرياً بإحداثيات المركز ونصف القطر بالمتر. عند خروج السائق من جميع المناطق النشطة يصل تنبيه للمدير.',textAlign:TextAlign.right,style:TextStyle(color:Colors.black54,fontSize:12)),
   field(zoneName,'اسم المنطقة'),
   Row(children:[Expanded(child:field(zoneLng,'خط الطول',type:TextInputType.number)),const SizedBox(width:8),Expanded(child:field(zoneLat,'خط العرض',type:TextInputType.number))]),
   field(zoneRadius,'نصف القطر بالمتر',type:TextInputType.number),
   FilledButton.icon(onPressed:busy?null:createZone,icon:const Icon(Icons.add_location_alt),label:const Text('إضافة منطقة')),
   const Divider(),
   if(zones.isEmpty)const Text('لم تتم إضافة مناطق بعد',textAlign:TextAlign.right),
   ...zones.map((z)=>ListTile(contentPadding:EdgeInsets.zero,title:Text((z['name']??'منطقة').toString(),textAlign:TextAlign.right),subtitle:Text('نصف القطر ${z['radius_m']} متر',textAlign:TextAlign.right),trailing:Switch(value:z['active']==true,onChanged:(_)=>toggleZone(z)))),
   const Divider(),const Text('تنبيهات الخروج الأخيرة',textAlign:TextAlign.right,style:TextStyle(fontWeight:FontWeight.bold,color:navy)),
   if(events.isEmpty)const Text('لا توجد تنبيهات خروج مسجلة',textAlign:TextAlign.right),
   ...events.take(5).map((e)=>ListTile(dense:true,leading:const Icon(Icons.warning_amber,color:Colors.deepOrange),title:Text((e['full_name']??'سائق').toString(),textAlign:TextAlign.right),subtitle:Text('خارج النطاق • ${e['created_at']}',textAlign:TextAlign.right,style:const TextStyle(fontSize:10))))
  ])
 ]));
}


class AdminBroadcastPage extends StatefulWidget {
 const AdminBroadcastPage({super.key});
 @override State<AdminBroadcastPage> createState()=>_AdminBroadcastPageState();
}
class _AdminBroadcastPageState extends State<AdminBroadcastPage> {
 final titleController=TextEditingController();
 final bodyController=TextEditingController();
 String kind='warning';
 String tone='alert';
 bool sending=false;
 String? error;
 String get defaultTitle=>kind=='weather'?'تنبيه جوي من الإدارة':kind=='notice'?'تنويه من الإدارة':'تحذير إداري مهم';
 @override void dispose(){titleController.dispose();bodyController.dispose();super.dispose();}
 Future<void> sendBroadcast()async{
  final body=bodyController.text.trim();
  final title=titleController.text.trim().isEmpty?defaultTitle:titleController.text.trim();
  if(body.isEmpty){setState(()=>error='اكتب نص التنبيه قبل الإرسال.');return;}
  final confirmed=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(
   title:const Text('تأكيد إرسال التنبيه'),
   content:Text('سيتم إرسال «$title» إلى جميع السائقين النشطين الذين فعّلوا إشعارات TRKE1. هل تريد المتابعة؟',textAlign:TextAlign.right),
   actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),FilledButton.icon(onPressed:()=>Navigator.pop(ctx,true),icon:const Icon(Icons.send),label:const Text('إرسال للجميع'))]
  ));
  if(confirmed!=true||!mounted)return;
  setState(()=>{sending=true,error=null});
  try{
   final result=await Api.call('POST','/admin/notifications',{'type':kind,'title':title,'body':body,'tone':tone});
   if(!mounted)return;
   final recipients=result['recipients'];
   ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تم إرسال التنبيه إلى ${recipients??'المشتركين'} من السائقين')));
   bodyController.clear();titleController.clear();
  }catch(e){if(mounted)setState(()=>error=e.toString().replaceFirst('Exception: ',''));}
  finally{if(mounted)setState(()=>sending=false);}
 }
 @override Widget build(BuildContext context)=>Scaffold(
  appBar:AppBar(title:const Text('تنبيهات الإدارة للميدانيين')),
  body:ListView(padding:const EdgeInsets.all(16),children:[
   Card(child:Padding(padding:const EdgeInsets.all(16),child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
    const Row(children:[Icon(Icons.campaign,color:orange,size:28),SizedBox(width:8),Expanded(child:Text('رسالة جماعية إلى السائقين',textAlign:TextAlign.right,style:TextStyle(fontSize:18,fontWeight:FontWeight.bold)))]),
    const SizedBox(height:8),
    const Text('أرسل تحذيراً عاجلاً أو تنويهاً إدارياً أو تنبيهاً عن الأمطار والضباب والرياح وحالة الطرق. لا تُرسل إلا المعلومات المؤكدة.',textAlign:TextAlign.right,style:TextStyle(color:Colors.black54,fontSize:12)),
    const SizedBox(height:16),
    DropdownButtonFormField<String>(value:kind,decoration:const InputDecoration(labelText:'نوع التنبيه',border:OutlineInputBorder()),items:const [
     DropdownMenuItem(value:'warning',child:Text('تحذير عاجل')),
     DropdownMenuItem(value:'notice',child:Text('تنويه إداري')),
     DropdownMenuItem(value:'weather',child:Text('تنبيه الطقس والطرق'))
    ],onChanged:sending?null:(v)=>setState(()=>kind=v??'warning')),
    const SizedBox(height:12),
    TextField(controller:titleController,maxLength:100,textAlign:TextAlign.right,decoration:const InputDecoration(labelText:'عنوان الإشعار (اختياري)',border:OutlineInputBorder())),
    const SizedBox(height:12),
    DropdownButtonFormField<String>(value:tone,decoration:const InputDecoration(labelText:'صوت التنبيه للمستلمين عند فتح التطبيق',border:OutlineInputBorder()),items:const [DropdownMenuItem(value:'alert',child:Text('نغمة واضحة')),DropdownMenuItem(value:'click',child:Text('نغمة هادئة'))],onChanged:sending?null:(v)=>setState(()=>tone=v??'alert')),
    const SizedBox(height:8),
    OutlinedButton.icon(onPressed:()=>SystemSound.play(tone=='click'?SystemSoundType.click:SystemSoundType.alert),icon:const Icon(Icons.volume_up),label:const Text('تجربة النغمة المختارة')),
    const SizedBox(height:8),
    TextField(controller:bodyController,minLines:4,maxLines:7,maxLength:1500,textAlign:TextAlign.right,decoration:const InputDecoration(labelText:'نص التنبيه',hintText:'مثال: بسبب الأمطار يرجى تخفيف السرعة وترك مسافة أمان...',alignLabelWithHint:true,border:OutlineInputBorder())),
    if(error!=null)Padding(padding:const EdgeInsets.only(bottom:10),child:Text(error!,textAlign:TextAlign.right,style:const TextStyle(color:Colors.red))),
    FilledButton.icon(onPressed:sending?null:sendBroadcast,icon:sending?const SizedBox(width:18,height:18,child:CircularProgressIndicator(strokeWidth:2)):const Icon(Icons.notifications_active),label:Text(sending?'جارٍ إرسال الإشعار...':'إرسال إلى جميع السائقين'),style:FilledButton.styleFrom(backgroundColor:kind=='warning'?Colors.deepOrange:blue,foregroundColor:Colors.white,padding:const EdgeInsets.symmetric(vertical:14)))
   ]))),
   const SizedBox(height:10),
   const ListTile(leading:Icon(Icons.info_outline,color:blue),title:Text('ملاحظة مهمة',textAlign:TextAlign.right),subtitle:Text('يصل الإشعار إلى أجهزة السائقين التي سمحت بإشعارات التطبيق. سيُحدّث التطبيق وسمّ دور المستخدم تلقائياً بعد تسجيل الدخول إلى النسخة الجديدة.',textAlign:TextAlign.right))
  ])
 );
}

class MessageContactsPage extends StatefulWidget {
  const MessageContactsPage({super.key});
  @override
  State<MessageContactsPage> createState() => _MessageContactsPageState();
}

class _MessageContactsPageState extends State<MessageContactsPage> {
  List<dynamic> contacts = [];
  bool loading = true;
  String? error;
  Timer? refreshTimer;
  io.Socket? inboxSocket;

  @override
  void initState() {
    super.initState();
    loadContacts();
    refreshTimer = Timer.periodic(const Duration(seconds: 5), (_) => loadContacts());
    inboxSocket = io.io(apiBase, io.OptionBuilder()
        .setTransports(['websocket'])
        .setAuth({'token': Api.token})
        .disableAutoConnect()
        .build());
    inboxSocket!.on('message:new', (_) => loadContacts());
    inboxSocket!.connect();
  }

  @override
  void dispose() {
    refreshTimer?.cancel();
    inboxSocket?.dispose();
    super.dispose();
  }

  Future<void> loadContacts() async {
    try {
      final result = await Api.call('GET', '/messages/contacts');
      if (!mounted) return;
      setState(() {
        contacts = List<dynamic>.from(result['contacts'] ?? []);
        error = null;
        loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        error = e.toString().replaceFirst('Exception: ', '');
        loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('محادثات الموظفين والرسائل الواردة'),
        actions: [
          IconButton(
            tooltip: 'تحديث القائمة',
            onPressed: loadContacts,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: loading
          ? const Center(child: CircularProgressIndicator())
          : error != null
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(error!, textAlign: TextAlign.center),
                      const SizedBox(height: 10),
                      FilledButton.icon(
                        onPressed: loadContacts,
                        icon: const Icon(Icons.refresh),
                        label: const Text('إعادة المحاولة'),
                      ),
                    ],
                  ),
                )
              : contacts.isEmpty
                  ? const Center(child: Text('لا يوجد موظفون متاحون للمراسلة حالياً'))
                  : ListView.separated(
                      padding: const EdgeInsets.all(12),
                      itemCount: contacts.length,
                      separatorBuilder: (_, __) => const Divider(height: 1),
                      itemBuilder: (context, index) {
                        final contact = contacts[index] as Map<String, dynamic>;
                        final id = contact['id'];
                        final name = (contact['full_name'] ?? 'موظف').toString();
                        final isManager = contact['role'] == 'manager';
                        final unread = int.tryParse((contact['unread_count'] ?? 0).toString()) ?? 0;
                        final preview = (contact['last_message'] ?? '').toString();
                        return ListTile(
                          leading: CircleAvatar(
                            backgroundColor: isManager
                                ? orange.withOpacity(.18)
                                : blue.withOpacity(.12),
                            child: Icon(
                              isManager ? Icons.admin_panel_settings : Icons.delivery_dining,
                              color: isManager ? orange : blue,
                            ),
                          ),
                          title: Text(name, textAlign: TextAlign.right),
                          subtitle: Text(
                            unread > 0
                                ? '$unread رسالة جديدة' + (preview.isNotEmpty ? ' • $preview' : '')
                                : (preview.isNotEmpty ? preview : (isManager ? 'الإدارة' : 'موظف')),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.right,
                          ),
                          trailing: unread > 0
                              ? CircleAvatar(
                                  radius: 13,
                                  backgroundColor: Colors.deepOrange,
                                  child: Text(unread > 99 ? '99+' : '$unread',
                                      style: const TextStyle(color: Colors.white, fontSize: 10)),
                                )
                              : const Icon(Icons.chat_bubble_outline),
                          onTap: () async {
                            await Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (_) => ChatPage(
                                  otherId: id,
                                  otherName: name,
                                ),
                              ),
                            );
                            if (mounted) loadContacts();
                          },
                        );
                      },
                    ),
    );
  }
}


class ChatPage extends StatefulWidget {
 const ChatPage({super.key,this.otherId,required this.otherName});
 final dynamic otherId;
 final String otherName;
 @override State<ChatPage> createState()=>_ChatPageState();
}
class _ChatPageState extends State<ChatPage> {
 final input=TextEditingController();
 final scroll=ScrollController();
 final picker=ImagePicker();
 final recorder=AudioRecorder();
 final audioPlayer=AudioPlayer();
 List<dynamic> messages=[];
 Timer? timer;
 io.Socket? socket;
 RTCPeerConnection? peer;
 MediaStream? localStream;
 final List<RTCIceCandidate> pendingRemoteCandidates=[];
 dynamic callRecipientId;
 dynamic get _peerId=>widget.otherId??callRecipientId;
 bool loading=false,sending=false,otherTyping=false,recording=false,callBusy=false,remoteDescriptionSet=false,callDialogOpen=false;
 String? error;
 Timer? typingTimer;
 dynamic incomingCall;
 bool get isManager=>Api.user?['role']=='manager';
 String get path=>widget.otherId==null?'/messages':'/messages?with=${widget.otherId}';
 @override void initState(){
  super.initState();
  load();
  if(widget.otherId==null)_resolveCallRecipient();
  timer=Timer.periodic(const Duration(seconds:4),(_)=>load());
  socket=io.io(apiBase,io.OptionBuilder().setTransports(['websocket']).setAuth({'token':Api.token}).disableAutoConnect().build());
  socket!.on('message:new',(payload){load();if(Api.user?['role']!='manager')_playIncomingSound();});
  socket!.on('message:delivered',(_)=>load());
  socket!.on('chat:typing',(payload){if(!mounted)return;final id=payload?['userId']?.toString();if(id!=null&&id!=Api.user?['id']?.toString())setState(()=>otherTyping=payload['typing']==true);});
  socket!.on('call:offer',_onIncomingOffer);
  socket!.on('call:answer',_onCallAnswer);
  socket!.on('call:ice',_onRemoteIce);
  socket!.on('call:end',(_)=>_closeCall(notify:false));
  socket!.connect();
 }
 @override void dispose(){timer?.cancel();typingTimer?.cancel();socket?.emit('chat:typing',{'recipientId':widget.otherId,'typing':false});socket?.dispose();input.dispose();scroll.dispose();recorder.dispose();audioPlayer.dispose();_closeCall(notify:false);super.dispose();}
 Future<void> _playIncomingSound()async{await playDriverAlertSound();}
 Future<void> _resolveCallRecipient() async {try{final r=await Api.call('GET','/messages/contacts');final contacts=List<dynamic>.from(r['contacts']??[]);final manager=contacts.where((x)=>x['role']=='manager').toList();if(manager.isNotEmpty&&mounted)setState(()=>callRecipientId=manager.first['id']);}catch(_){}}
 Future<void> load() async {
  if(loading)return;
  loading=true;
  try {
   final r=await Api.call('GET',path);
   if(!mounted)return;
   final rows=List<dynamic>.from(r['messages']??[]);
   setState(()=>{messages=rows,error=null});
   final myId=Api.user?['id']?.toString();
   final undelivered=rows.where((m)=>m['recipient_id']?.toString()==myId&&m['delivered_at']==null).map((m)=>int.tryParse((m['id']??'').toString())).whereType<int>().toList();
   if(undelivered.isNotEmpty) await Api.call('PATCH','/messages/delivered',{'ids':undelivered});
   if(widget.otherId!=null) await Api.call('PATCH','/messages/read',{'senderId':widget.otherId});
   else if(!isManager) await Api.call('PATCH','/messages/read',{});
   WidgetsBinding.instance.addPostFrameCallback((_){if(scroll.hasClients)scroll.jumpTo(scroll.position.maxScrollExtent);});
  } catch(e) {if(mounted)setState(()=>error=e.toString().replaceFirst('Exception: ',''));}
  finally {loading=false;}
 }
 Future<void> send() async {
  final body=input.text.trim();
  if(body.isEmpty||sending)return;
  socket?.emit('chat:typing',{'recipientId':widget.otherId,'typing':false});
  setState(()=>sending=true);
  try {await Api.call('POST','/messages',{'recipientId':widget.otherId,'body':body});input.clear();await load();}
  catch(e) {if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(e.toString().replaceFirst('Exception: ',''))));}
  finally {if(mounted)setState(()=>sending=false);}
 }
 Future<void> _uploadMedia(Uint8List bytes,String fileName,String contentType,String kind) async {
  if(sending)return;
  setState(()=>sending=true);
  try {
   final signed=await Api.call('POST','/media/presign',{'fileName':fileName,'contentType':contentType,'size':bytes.length});
   final uploadUrl=(signed['uploadUrl']??'').toString();
   final readUrl=(signed['publicUrl']??'').toString();
   if(uploadUrl.isEmpty||readUrl.isEmpty)throw Exception('لم يُصدر الخادم روابط تخزين صالحة للمرفق');
   final put=await http.put(Uri.parse(uploadUrl),headers:{'Content-Type':contentType},body:bytes).timeout(const Duration(seconds:90));
   if(put.statusCode<200||put.statusCode>=300)throw Exception('فشل رفع الملف إلى التخزين (HTTP ${put.statusCode})');
   final body='media:'+jsonEncode({'kind':kind,'url':readUrl,'name':fileName});
   await Api.call('POST','/messages',{'recipientId':widget.otherId,'body':body});
   await load();
  } catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(e.toString().replaceFirst('Exception: ',''))));}
  finally{if(mounted)setState(()=>sending=false);}
 }
 Future<void> _pickImage(ImageSource source) async {
  try {
   final file=await picker.pickImage(source:source,imageQuality:82,maxWidth:1800,maxHeight:1800);
   if(file==null)return;
   final ext=file.name.toLowerCase().split('.').last;
   final mime=ext=='png'?'image/png':ext=='webp'?'image/webp':'image/jpeg';
   await _uploadMedia(await file.readAsBytes(),file.name,mime,'image');
  }catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تعذر اختيار الصورة: $e')));}
 }
 Future<void> _toggleRecording() async {
  try {
   if(recording){
    final path=await recorder.stop();
    if(mounted)setState(()=>recording=false);
    if(path==null)return;
    final file=File(path);
    final bytes=await file.readAsBytes();
    await _uploadMedia(bytes,'voice-${DateTime.now().millisecondsSinceEpoch}.m4a','audio/mp4','audio');
   }else{
    if(!await recorder.hasPermission())throw Exception('يرجى السماح لتطبيق TRKE1 باستخدام الميكروفون من إعدادات الهاتف');
    final dir=await getTemporaryDirectory();
    final path='${dir.path}/trke1-${DateTime.now().millisecondsSinceEpoch}.m4a';
    await recorder.start(const RecordConfig(encoder:AudioEncoder.aacLc,bitRate:64000,sampleRate:24000),path:path);
    if(mounted)setState(()=>recording=true);
   }
  }catch(e){if(mounted){setState(()=>recording=false);ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(e.toString().replaceFirst('Exception: ',''))));}}
 }
 Widget _messageBody(dynamic raw){
  final body=(raw??'').toString();
  if(!body.startsWith('media:'))return Text(body,textAlign:TextAlign.right,style:const TextStyle(fontSize:15,color:navy));
  try{
   final media=jsonDecode(body.substring(6)) as Map<String,dynamic>;
   final url=media['url'].toString();
   if(media['kind']=='image')return GestureDetector(onTap:()=>showDialog(context:context,builder:(_)=>Dialog(child:InteractiveViewer(child:Image.network(url,fit:BoxFit.contain)))),child:ClipRRect(borderRadius:BorderRadius.circular(10),child:Image.network(url,width:230,height:190,fit:BoxFit.cover,errorBuilder:(_,__,___)=>const Text('تعذر تحميل الصورة'))));
   return Row(mainAxisSize:MainAxisSize.min,children:[IconButton(onPressed:()=>audioPlayer.play(UrlSource(url)),icon:const Icon(Icons.play_circle_fill,color:blue,size:34)),const Text('رسالة صوتية',style:TextStyle(color:navy))]);
  }catch(_){return const Text('مرفق غير صالح',style:TextStyle(color:Colors.red));}
 }
 Future<Map<String,dynamic>> _iceConfig() async {
  final result=await Api.call('GET','/calls/ice');
  return Map<String,dynamic>.from(result);
 }
 Future<void> _createPeer() async {
  final cfg=await _iceConfig();
  if(cfg['turnConfigured']!=true) debugPrint('TRKE1 calling: TURN relay is not configured; some mobile networks may block peer-to-peer audio.');
  final servers=List<Map<String,dynamic>>.from(cfg['iceServers']??[]);
  if(servers.isEmpty) throw Exception('خوادم الاتصال غير متاحة حالياً');
  peer=await createPeerConnection({'iceServers':servers,'iceCandidatePoolSize':10,'sdpSemantics':'unified-plan'});
  remoteDescriptionSet=false;
  final microphone=await ph.Permission.microphone.request();
  if(!microphone.isGranted){
   if(microphone.isPermanentlyDenied)throw Exception('إذن الميكروفون مرفوض نهائياً. افتح إعدادات التطبيق واسمح باستخدام الميكروفون.');
   throw Exception('يجب السماح باستخدام الميكروفون لإجراء المكالمات الصوتية.');
  }
  localStream=await navigator.mediaDevices.getUserMedia({'audio':true,'video':false});
  for(final track in localStream!.getAudioTracks()){track.enabled=true;await peer!.addTrack(track,localStream!);}
  peer!.onTrack=(event){
   if(event.track.kind=='audio')event.track.enabled=true;
   if(event.streams.isNotEmpty){for(final track in event.streams.first.getAudioTracks()){track.enabled=true;}}
   Helper.setSpeakerphoneOn(true);
  };
  peer!.onIceCandidate=(candidate){if(candidate.candidate!=null&&_peerId!=null)socket?.emit('call:ice',{'recipientId':_peerId,'candidate':candidate.toMap()});};
  peer!.onIceConnectionState=(state){
   debugPrint('TRKE1 ICE state: $state');
   if(mounted&&state==RTCIceConnectionState.RTCIceConnectionStateFailed)
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('تعذر الوصول للطرف الآخر. تحقق من اتصال الإنترنت وإعداد خادم TURN.')));
  };
  peer!.onConnectionState=(state){
   debugPrint('TRKE1 peer state: $state');
   if(mounted&&state==RTCPeerConnectionState.RTCPeerConnectionStateFailed)
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('تعذر إنشاء الاتصال. تحقق من خدمة الاتصال والشبكة.')));
  };
  await Helper.setSpeakerphoneOn(true);
 }
 Future<void> _startCall() async {
  if(callBusy)return;
  setState(()=>callBusy=true);
  try{
   if(_peerId==null)await _resolveCallRecipient();
   if(_peerId==null)throw Exception('لم يتم العثور على حساب الإدارة لإجراء المكالمة.');
   if(socket?.connected!=true){socket?.connect();await Future.delayed(const Duration(milliseconds:700));}
   if(socket?.connected!=true)throw Exception('تعذر الاتصال بخدمة المكالمات. تحقق من الإنترنت ثم أعد المحاولة.');
   pendingRemoteCandidates.clear();
   await _createPeer();
   final offer=await peer!.createOffer({'offerToReceiveAudio':true,'offerToReceiveVideo':false});
   await peer!.setLocalDescription(offer);
   socket!.emit('call:offer',{'recipientId':_peerId,'sdp':offer.toMap()});
   if(mounted){callDialogOpen=true;showDialog(context:context,barrierDismissible:false,builder:(_)=>AlertDialog(title:Text('اتصال بـ ${widget.otherName}'),content:const Text('جارٍ الاتصال...'),actions:[TextButton(onPressed:()=>_closeCall(),child:const Text('إنهاء'))]));}
  }catch(e){await _closeCall(notify:false);if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تعذر بدء المكالمة: $e')));}
 }
 void _onIncomingOffer(dynamic payload) {
  if(!mounted||callBusy)return;
  final senderId=payload?['senderId'];
  if(senderId==null)return;
  if(widget.otherId!=null && senderId.toString()!=widget.otherId.toString())return;
  if(widget.otherId==null){
   if(isManager)return;
   callRecipientId=senderId;
  }
  setState(()=>incomingCall=payload);
  showDialog(context:context,builder:(_)=>AlertDialog(title:Text('مكالمة واردة من ${widget.otherName}'),content:const Text('هل تريد الرد على المكالمة الصوتية؟'),actions:[TextButton(onPressed:(){Navigator.pop(context);socket?.emit('call:end',{'recipientId':_peerId});setState(()=>incomingCall=null);},child:const Text('رفض')),FilledButton(onPressed:(){Navigator.pop(context);_acceptCall(payload);},child:const Text('رد'))]));
 }
 Future<void> _acceptCall(dynamic payload) async {
  setState(()=>callBusy=true);
  try{
   await _createPeer();
   final sdp=payload['sdp'];
   await peer!.setRemoteDescription(RTCSessionDescription(sdp['sdp'],sdp['type']));remoteDescriptionSet=true;
   for(final candidate in pendingRemoteCandidates){await peer!.addCandidate(candidate);}pendingRemoteCandidates.clear();
   final answer=await peer!.createAnswer();
   await peer!.setLocalDescription(answer);
   socket?.emit('call:answer',{'recipientId':_peerId,'sdp':answer.toMap()});
   setState(()=>incomingCall=null);
   if(mounted){callDialogOpen=true;showDialog(context:context,barrierDismissible:false,builder:(_)=>AlertDialog(title:Text('مكالمة مع ${widget.otherName}'),content:const Text('المكالمة الصوتية نشطة'),actions:[TextButton(onPressed:()=>_closeCall(),child:const Text('إنهاء المكالمة'))]));}
  }catch(e){await _closeCall(notify:false);if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تعذر الرد: $e')));}
 }
 Future<void> _onCallAnswer(dynamic payload) async {
  if(payload?['senderId']?.toString()!=_peerId?.toString()||peer==null)return;
  try{
   final sdp=payload?['sdp'];
   if(sdp is! Map||sdp['sdp']==null||sdp['type']==null)throw Exception('بيانات الرد على المكالمة غير مكتملة');
   await peer!.setRemoteDescription(RTCSessionDescription(sdp['sdp'].toString(),sdp['type'].toString()));
   remoteDescriptionSet=true;
   for(final candidate in pendingRemoteCandidates){await peer!.addCandidate(candidate);}
   pendingRemoteCandidates.clear();
  }catch(e){
   debugPrint('TRKE1 call answer error: $e');
   await _closeCall(notify:false);
   if(mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('تعذر إكمال المكالمة. تحقق من الشبكة وأذونات الميكروفون.')));
  }
 }
 Future<void> _onRemoteIce(dynamic payload) async {
  if(payload?['senderId']?.toString()!=_peerId?.toString())return;
  try{
   final c=payload?['candidate'];
   if(c is Map&&c['candidate']!=null){
    final candidate=RTCIceCandidate(c['candidate'].toString(),c['sdpMid']?.toString(),c['sdpMLineIndex'] is num?(c['sdpMLineIndex'] as num).toInt():null);
    if(peer!=null&&remoteDescriptionSet)await peer!.addCandidate(candidate);else pendingRemoteCandidates.add(candidate);
   }
  }catch(e){debugPrint('TRKE1 remote ICE candidate error: $e');}
 }
 Future<void> _closeCall({bool notify=true}) async {
  if(notify&&_peerId!=null)socket?.emit('call:end',{'recipientId':_peerId});
  try{for(final track in localStream?.getTracks()??[]){track.stop();}await localStream?.dispose();await peer?.close();await peer?.dispose();}catch(_){}
  localStream=null;peer=null;remoteDescriptionSet=false;pendingRemoteCandidates.clear();
  try { await Helper.setSpeakerphoneOn(false); } catch (_) {}
  if(mounted){setState(()=>callBusy=false);if(callDialogOpen){callDialogOpen=false;final nav=Navigator.of(context);if(nav.canPop())nav.pop();}}
 }
 @override Widget build(BuildContext context) {
  final myId=Api.user?['id'];
  return Scaffold(
   appBar:AppBar(title:Column(crossAxisAlignment:CrossAxisAlignment.end,children:[Text(widget.otherName,style:const TextStyle(fontSize:17)),Text(otherTyping?t('يكتب الآن...','typing...'):t('متصل بالمحادثة','Chat active'),style:const TextStyle(fontSize:10,color:Colors.white70))]),actions:[if(widget.otherId!=null||callRecipientId!=null)IconButton(tooltip:'مكالمة صوتية',onPressed:callBusy?null:_startCall,icon:const Icon(Icons.call)),IconButton(onPressed:load,icon:const Icon(Icons.refresh))]),
   body:Column(children:[
    Container(width:double.infinity,padding:const EdgeInsets.symmetric(horizontal:14,vertical:9),decoration:const BoxDecoration(gradient:LinearGradient(colors:[Color(0xffeaf2ff),Color(0xfffff1df)])),child:const Text('تواصل سريع بين الإدارة والموظفين والسائقين • لا تشارك كلمات المرور أو بيانات حساسة',textAlign:TextAlign.right,style:TextStyle(fontSize:11,color:navy))),
    if(error!=null)Padding(padding:const EdgeInsets.all(8),child:Text(error!,style:const TextStyle(color:Colors.red))),
    Expanded(child:messages.isEmpty?const Center(child:Text('لا توجد رسائل بعد. ابدأ المحادثة الآن.',style:TextStyle(color:Colors.black54))):ListView.builder(controller:scroll,padding:const EdgeInsets.all(12),itemCount:messages.length,itemBuilder:(c,i){
     final m=messages[i];final mine=m['sender_id'].toString()==myId.toString();final when=baghdadDateTime(m['created_at']);
     return Align(alignment:mine?Alignment.centerRight:Alignment.centerLeft,child:Container(constraints:const BoxConstraints(maxWidth:310),margin:const EdgeInsets.symmetric(vertical:5),padding:const EdgeInsets.symmetric(horizontal:13,vertical:9),decoration:BoxDecoration(color:mine?const Color(0xffdceaff):const Color(0xffedf2fa),borderRadius:BorderRadius.only(topLeft:const Radius.circular(15),topRight:const Radius.circular(15),bottomLeft:Radius.circular(mine?15:3),bottomRight:Radius.circular(mine?3:15))),child:Column(crossAxisAlignment:CrossAxisAlignment.end,children:[_messageBody(m['body']),const SizedBox(height:4),Row(mainAxisSize:MainAxisSize.min,children:[Text(when==null?'':TimeOfDay.fromDateTime(when).format(context),style:const TextStyle(fontSize:10,color:Colors.black54)),if(mine)Padding(padding:const EdgeInsets.only(left:6),child:Text(m['read_at']!=null?'• مقروء':m['delivered_at']!=null?'• تم التسليم':'• تم الإرسال',style:const TextStyle(fontSize:10,color:Colors.black54)))])])));
    })),
    SafeArea(top:false,child:Padding(padding:const EdgeInsets.fromLTRB(6,7,6,10),child:Row(children:[
     IconButton(onPressed:sending?null:()=>showModalBottomSheet(context:context,builder:(_)=>SafeArea(child:Wrap(children:[ListTile(leading:const Icon(Icons.photo_library),title:const Text('اختيار صورة'),onTap:(){Navigator.pop(context);_pickImage(ImageSource.gallery);}),ListTile(leading:const Icon(Icons.camera_alt),title:const Text('التقاط صورة'),onTap:(){Navigator.pop(context);_pickImage(ImageSource.camera);})]))),icon:const Icon(Icons.image,color:blue)),
     IconButton(onPressed:sending?null:_toggleRecording,icon:Icon(recording?Icons.stop_circle:Icons.mic,color:recording?Colors.red:blue)),
     IconButton.filled(onPressed:sending?null:send,style:IconButton.styleFrom(backgroundColor:orange,foregroundColor:navy),icon:sending?const SizedBox(width:18,height:18,child:CircularProgressIndicator(strokeWidth:2)):const Icon(Icons.send)),
     const SizedBox(width:6),
     Expanded(child:TextField(controller:input,minLines:1,maxLines:4,textAlign:TextAlign.right,onChanged:(v){socket?.emit('chat:typing',{'recipientId':widget.otherId,'typing':v.trim().isNotEmpty});typingTimer?.cancel();typingTimer=Timer(const Duration(seconds:2),()=>socket?.emit('chat:typing',{'recipientId':widget.otherId,'typing':false}));},onSubmitted:(_)=>send(),decoration:InputDecoration(hintText:recording?'جارٍ تسجيل رسالة صوتية...':t('اكتب رسالتك...','Type a message...'),filled:true,fillColor:Colors.white,contentPadding:const EdgeInsets.symmetric(horizontal:15,vertical:12),border:OutlineInputBorder(borderRadius:BorderRadius.circular(22),borderSide:BorderSide.none))))
    ])))
   ])
  );
 }
}

class DriverPage extends StatefulWidget{const DriverPage({super.key});@override State<DriverPage> createState()=>_DriverState();}
class _DriverState extends State<DriverPage> with SingleTickerProviderStateMixin, WidgetsBindingObserver{
 StreamSubscription<Position>? sub;StreamSubscription<ServiceStatus>? gpsStatusSub;Timer? heartbeat,shiftTimer,clock;io.Socket? driverSocket;late final AnimationController bikeWheelController;double speedKmh=0;DateTime? lastPositionAt;bool islandExpanded=false;String islandFocus='gps';
 bool tracking=false,busy=false,ending=false,loadingShift=false,alertSoundEnabled=true,networkConnected=false,gpsEnabled=true,loadingRoadReports=false;
 List<dynamic> roadReports=[];
 int unreadMessages=0;
 final GlobalKey _driverMapKey=GlobalKey();
 ml.MapController? _driverMapController;
 bool _driverMapReady=false;
 double driverHeading=0;
 String status='التتبع متوقف';double km=0;Position? previous,current;
 Map<String,dynamic>? shift;DateTime now=baghdadNow();
 bool get activeShift=>shift?['status']=='active'&&baghdadDateTime(shift?['end_at'])?.isAfter(now)==true;
 bool get scheduledShift=>shift?['status']=='scheduled';
 DateTime? get shiftStart=>baghdadDateTime(shift?['start_at']);
 DateTime? get shiftEnd=>baghdadDateTime(shift?['end_at']);
 @override void initState(){super.initState();WidgetsBinding.instance.addObserver(this);bikeWheelController=AnimationController(vsync:this,duration:const Duration(milliseconds:350));SharedPreferences.getInstance().then((p){if(mounted)setState(()=>alertSoundEnabled=p.getBool('driver_alert_sound')??true);});driverSocket=io.io(apiBase,io.OptionBuilder().setTransports(['websocket']).setAuth({'token':Api.token}).disableAutoConnect().build());driverSocket!.onConnect((_) {if(mounted)setState(()=>networkConnected=true);});
 driverSocket!.onDisconnect((_) {if(mounted)setState(()=>networkConnected=false);});
 driverSocket!.onConnectError((_) {if(mounted)setState(()=>networkConnected=false);});
 driverSocket!.on('message:new',(_){playDriverAlertSound();refreshUnreadMessages();});driverSocket!.on('road-report:new',(_){loadRoadReports();});driverSocket!.on('road-report:confirmed',(_){loadRoadReports();});driverSocket!.on('road-report:closed',(_){loadRoadReports();});
 driverSocket!.connect();
 refreshUnreadMessages();
 gpsStatusSub=Geolocator.getServiceStatusStream().listen((v){if(mounted)setState(()=>gpsEnabled=v==ServiceStatus.enabled);});
 Geolocator.isLocationServiceEnabled().then((v){if(mounted)setState(()=>gpsEnabled=v);});
 loadShift();loadRoadReports();shiftTimer=Timer.periodic(const Duration(seconds:15),(_)=>loadShift());clock=Timer.periodic(const Duration(seconds:1),(_){if(!mounted)return;setState(()=>now=baghdadNow());if(lastPositionAt!=null&&DateTime.now().difference(lastPositionAt!)>const Duration(seconds:30)){speedKmh=0;bikeWheelController.stop();}if(tracking&&shiftEnd!=null&&!now.isBefore(shiftEnd!)){stopGps('انتهى وقت الشفت تلقائياً');loadShift();}});}
 @override void didChangeAppLifecycleState(AppLifecycleState state){if(state==AppLifecycleState.resumed){driverSocket?.connect();_restoreAfterResume();}}
 Future<void> _restoreAfterResume()async{try{await Api.call('GET','/health');if(mounted)setState(()=>networkConnected=true);await Future.wait([refreshUnreadMessages(),loadShift(),loadRoadReports()]);}catch(_){if(mounted)setState(()=>networkConnected=false);driverSocket?.connect();}}
 Future<void> loadRoadReports()async{if(loadingRoadReports)return;loadingRoadReports=true;try{final r=await Api.call('GET','/road-reports');if(mounted)setState(()=>roadReports=List<dynamic>.from(r['reports']??[]));}catch(_){}finally{loadingRoadReports=false;}}
 Future<void> confirmRoadReport(dynamic report)async{try{await Api.call('POST','/road-reports/${report['id']}/confirm',{});await loadRoadReports();if(mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('تم تسجيل تأكيدك للبلاغ.')));}catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(e.toString().replaceFirst('Exception: ',''))));}}
 Future<void> refreshUnreadMessages()async{
  try{
   final response=await Api.call('GET','/messages');
   final rows=List<dynamic>.from(response['messages']??[]);
   final myId=Api.user?['id']?.toString();
   final count=rows.where((m)=>m['recipient_id']?.toString()==myId&&m['read_at']==null).length;
   if(mounted)setState(()=>unreadMessages=count);
  }catch(_){}
 }
 Future<void> toggleAlertSound()async{final p=await SharedPreferences.getInstance();alertSoundEnabled=!alertSoundEnabled;await p.setBool('driver_alert_sound',alertSoundEnabled);if(mounted){setState((){});ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(alertSoundEnabled?'تم تشغيل صوت التنبيهات':'تم كتم صوت التنبيهات')));}}
 Future<void> openSoundSettings()async{final prefs=await SharedPreferences.getInstance();String tone=prefs.getString('driver_alert_tone')??'alert';bool enabled=prefs.getBool('driver_alert_sound')??true;bool notificationsEnabled=prefs.getBool('driver_notifications_enabled')??true;if(!mounted)return;await showModalBottomSheet<void>(context:context,builder:(sheet)=>StatefulBuilder(builder:(ctx,setSheet)=>SafeArea(child:Padding(padding:const EdgeInsets.all(18),child:Column(mainAxisSize:MainAxisSize.min,children:[const Text('إعدادات الإشعارات والصوت',style:TextStyle(fontSize:18,fontWeight:FontWeight.bold)),SwitchListTile(value:notificationsEnabled,title:const Text('استقبال إشعارات الإدارة'),subtitle:const Text('إيقافه يمنع وصول الإشعارات إلى هذا الجهاز'),onChanged:(v)async{notificationsEnabled=v;await prefs.setBool('driver_notifications_enabled',v);if(v){OneSignalService.optIn();}else{OneSignalService.optOut();}setSheet((){});}),SwitchListTile(value:enabled,title:const Text('تشغيل صوت التنبيهات'),onChanged:(v)async{enabled=v;await prefs.setBool('driver_alert_sound',v);setSheet((){});if(mounted)setState(()=>alertSoundEnabled=v);}),RadioListTile<String>(value:'alert',groupValue:tone,title:const Text('نغمة تنبيه واضحة'),onChanged:(v)async{tone=v!;await prefs.setString('driver_alert_tone',tone);setSheet((){});}),RadioListTile<String>(value:'click',groupValue:tone,title:const Text('نغمة هادئة'),onChanged:(v)async{tone=v!;await prefs.setString('driver_alert_tone',tone);setSheet((){});}),const SizedBox(height:6),FilledButton.icon(onPressed:enabled?()=>SystemSound.play(tone=='click'?SystemSoundType.click:SystemSoundType.alert):null,icon:const Icon(Icons.volume_up),label:const Text('تجربة الصوت')),const SizedBox(height:6)])))));if(mounted){final p=await SharedPreferences.getInstance();setState(()=>alertSoundEnabled=p.getBool('driver_alert_sound')??true);}}
 Future<Position?> _getReportPosition()async{
  try{
   var permission=await Geolocator.checkPermission();
   if(permission==LocationPermission.denied)permission=await Geolocator.requestPermission();
   if(permission==LocationPermission.denied||permission==LocationPermission.deniedForever||!await Geolocator.isLocationServiceEnabled())return current;
   return await Geolocator.getCurrentPosition(locationSettings:const LocationSettings(accuracy:LocationAccuracy.high)).timeout(const Duration(seconds:12));
  }catch(_){return current;}
 }
 Future<void> sendEmergencyAlert()async{
  final confirmed=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(
   title:const Text('طلب استغاثة طارئ؟'),
   content:const Text('سيتم إرسال رسالة عاجلة إلى الإدارة مع موقعك الحالي إن أمكن. استخدمها عند وجود خطر حقيقي أو حادث.'),
   actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),FilledButton(style:FilledButton.styleFrom(backgroundColor:Colors.red),onPressed:()=>Navigator.pop(ctx,true),child:const Text('إرسال الاستغاثة'))]));
  if(confirmed!=true)return;
  try{
   final p=await _getReportPosition();
   final location=p==null?'الموقع الحالي غير متاح': 'الموقع: ${p.latitude}, ${p.longitude}\nالخريطة: https://maps.google.com/?q=${p.latitude},${p.longitude}';
   await Api.call('POST','/messages',{'body':'🆘 استغاثة طارئة من ${Api.user?['role']=='employee'?'الموظف':'السائق'} ${Api.user?['fullName']??''}. أرجو التواصل فوراً.\n$location'});
   if(mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(backgroundColor:Colors.red,content:Text('تم إرسال الاستغاثة إلى الإدارة. حاول الاتصال بها أيضاً إذا كان الخطر فورياً.')));
  }catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تعذر إرسال الاستغاثة: ${e.toString().replaceFirst('Exception: ','')}')));}
 }
  Future<void> sendRoadReport(String kind)async{
   try{
    final p=await _getReportPosition();
    if(p==null){if(mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('تعذر تحديد موقع البلاغ. فعّل GPS وحاول مجدداً.')));return;}
    await Api.call('POST','/road-reports',{'category':kind,'latitude':p.latitude,'longitude':p.longitude});
    await loadRoadReports();
    if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تم نشر بلاغ ${_roadReportLabel(kind)} على خريطتي الموظف والمدير.')));
   }catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('تعذر إرسال البلاغ: ${e.toString().replaceFirst('Exception: ','')}')));}
  }
Future<void> loadShift()async{if(loadingShift)return;loadingShift=true;try{final r=await Api.call('GET','/shift/current');if(!mounted)return;final next=r['shift']==null?null:Map<String,dynamic>.from(r['shift']);setState(()=>shift=next);if(tracking&&(next==null||next['status']!='active'))await stopGps('انتهى الشفت وتوقف GPS تلقائياً');if(next?['status']=='active'&&shiftStart!=null&&!now.isBefore(shiftStart!)&&!tracking&&mounted){setState(()=>status='بدأ دوامك، جارٍ تفعيل التتبع تلقائياً');await toggle();}}catch(e){if(mounted)setState(()=>status='تعذر تحميل الشفت: '+e.toString().replaceFirst('Exception: ',''));}finally{loadingShift=false;}}
 Future<void> requestShift()async{final today=baghdadNow();final date=await showDatePicker(context:context,initialDate:today.add(const Duration(days:1)),firstDate:today,lastDate:today.add(const Duration(days:30)));if(date==null||!mounted)return;final time=await showTimePicker(context:context,initialTime:const TimeOfDay(hour:9,minute:0));if(time==null||!mounted)return;final start=DateTime(date.year,date.month,date.day,time.hour,time.minute);final end=start.add(const Duration(hours:8));try{await Api.call('POST','/shift/request',{'startAt':baghdadToUtc(start).toIso8601String(),'endAt':baghdadToUtc(end).toIso8601String()});if(mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('تم إرسال طلب الدوام إلى الإدارة للموافقة')));await loadShift();}catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(e.toString().replaceFirst('Exception: ',''))));}}
void _followDriver(Position p){if(!_driverMapReady)return;_driverMapController?.moveCamera(ml.CameraUpdate.position(center:ml.Geographic(lon:p.longitude,lat:p.latitude),zoom:16));}
void _updateDriverHeading(Position p){
 if(previous==null)return;
 final distance=Geolocator.distanceBetween(previous!.latitude,previous!.longitude,p.latitude,p.longitude);
 if(distance<2)return;
 final lat1=previous!.latitude*math.pi/180,lat2=p.latitude*math.pi/180;
 final dLon=(p.longitude-previous!.longitude)*math.pi/180;
 final y=math.sin(dLon)*math.cos(lat2);
 final x=math.cos(lat1)*math.sin(lat2)-math.sin(lat1)*math.cos(lat2)*math.cos(dLon);
 final bearing=(math.atan2(y,x)*180/math.pi+360)%360;
 if(bearing.isFinite)driverHeading=bearing;
}
Future<void> stopGps(String message)async{await sub?.cancel();sub=null;heartbeat?.cancel();heartbeat=null;await stopBackgroundTracking();if(mounted)setState(()=>{tracking=false,status=message});}
 Future<void> ensureLocationPermissions()async{
  await bgNotifications.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()?.requestNotificationsPermission();
  var permission=await Geolocator.checkPermission();
  if(permission==LocationPermission.denied)permission=await Geolocator.requestPermission();
  if(permission==LocationPermission.denied||permission==LocationPermission.deniedForever)throw Exception('اسمح للتطبيق بالوصول إلى الموقع من إعدادات الهاتف');
  if(!await Geolocator.isLocationServiceEnabled())throw Exception('فعّل خدمة GPS قبل بدء الشفت');
  if(permission!=LocationPermission.always){
   final open=await showDialog<bool>(context:context,builder:(x)=>AlertDialog(
    title:const Text('السماح بالموقع في الخلفية'),
    content:const Text('حتى يستمر إرسال موقعك عند إطفاء الشاشة أو تصغير التطبيق، افتح إعدادات أذونات TRKE1 واختر الموقع ثم «السماح طوال الوقت».'),
    actions:[TextButton(onPressed:()=>Navigator.pop(x,false),child:const Text('لاحقاً')),FilledButton(onPressed:()=>Navigator.pop(x,true),child:const Text('فتح الإعدادات'))]));
   if(open==true){await Geolocator.openAppSettings();await Future<void>.delayed(const Duration(seconds:2));permission=await Geolocator.checkPermission();}
   if(permission!=LocationPermission.always)throw Exception('يلزم اختيار «السماح طوال الوقت» لتفعيل التتبع عند إطفاء الشاشة');
  }
 }
 Future<void> toggle()async{if(tracking)return;if(!activeShift){ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('زر GPS متاح أثناء الشفت المحدد من الإدارة فقط')));return;}setState(()=>busy=true);try{await ensureLocationPermissions();await startBackgroundTracking();setState(()=>{tracking=true,status='التتبع يعمل في الخلفية طوال مدة الشفت'});sub=Geolocator.getPositionStream(locationSettings:const LocationSettings(accuracy:LocationAccuracy.high,distanceFilter:5)).listen((v)async{try{final motionNow=DateTime.now();if(previous!=null&&lastPositionAt!=null){final ms=motionNow.difference(lastPositionAt!).inMilliseconds;if(ms>0)speedKmh=Geolocator.distanceBetween(previous!.latitude,previous!.longitude,v.latitude,v.longitude)/ms*3600;}if(previous!=null)km+=Geolocator.distanceBetween(previous!.latitude,previous!.longitude,v.latitude,v.longitude)/1000;_updateDriverHeading(v);previous=v;lastPositionAt=motionNow;if(speedKmh>1){if(!bikeWheelController.isAnimating)bikeWheelController.repeat();}else{bikeWheelController.stop();}current=v;if(mounted){setState(()=>status='آخر إرسال: '+TimeOfDay.fromDateTime(baghdadNow()).format(context));_followDriver(v);}}catch(e){if(mounted){setState(()=>status=e.toString().replaceFirst('Exception: ',''));if(e.toString().contains('خارج وقت الشفت')){await stopGps('انتهى وقت الشفت');await loadShift();}}}},onError:(e){if(mounted)setState(()=>status='خطأ في GPS: '+e.toString());});heartbeat=Timer.periodic(const Duration(seconds:5),(_)async{try{if(!activeShift){await stopGps('انتهى وقت الشفت');return;}final v=await Geolocator.getCurrentPosition(locationSettings:const LocationSettings(accuracy:LocationAccuracy.high));final motionNow=DateTime.now();if(previous!=null&&lastPositionAt!=null){final ms=motionNow.difference(lastPositionAt!).inMilliseconds;if(ms>0)speedKmh=Geolocator.distanceBetween(previous!.latitude,previous!.longitude,v.latitude,v.longitude)/ms*3600;}_updateDriverHeading(v);previous=v;lastPositionAt=motionNow;if(speedKmh>1){if(!bikeWheelController.isAnimating)bikeWheelController.repeat();}else{bikeWheelController.stop();}current=v;if(mounted){setState(()=>status='آخر إرسال: '+TimeOfDay.fromDateTime(baghdadNow()).format(context));_followDriver(v);}}catch(e){if(mounted)setState(()=>status='تعذر تحديث الموقع: '+e.toString());}});}catch(e){if(mounted)setState(()=>status=e.toString().replaceFirst('Exception: ',''));}finally{if(mounted)setState(()=>busy=false);}}
 Future<void> endShift()async{final ok=await showDialog<bool>(context:context,builder:(x)=>AlertDialog(title:const Text('هل أنت متأكد من إنهاء الشفت؟'),content:const Text('سيتم إنهاء دوامك وإيقاف التتبع بعد التأكيد.'),actions:[TextButton(onPressed:()=>Navigator.pop(x,false),child:const Text('إلغاء')),FilledButton(onPressed:()=>Navigator.pop(x,true),child:const Text('تأكيد إنهاء الشفت'))]));if(ok!=true)return;setState(()=>ending=true);try{await Api.call('POST','/shift/end');await stopGps('انتهى دوامك. تم إيقاف GPS والتتبع في الخلفية.');await loadShift();if(mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('تم إنهاء الشفت بنجاح')));}catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(e.toString().replaceFirst('Exception: ',''))));}finally{if(mounted)setState(()=>ending=false);}}
 Future<void> openWhatsApp()async{final uri=Uri.parse('whatsapp://send');try{final ok=await launchUrl(uri,mode:LaunchMode.externalApplication);if(!ok&&mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('تعذر فتح واتساب؛ تأكد من تثبيته على الهاتف.')));}catch(_){if(mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('تعذر فتح واتساب؛ تأكد من تثبيته على الهاتف.')));}}
 Future<void> callManager()async{final phone=MANAGER_PHONE.trim();if(phone.isEmpty){ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('أضف رقم المدير في الثابت MANAGER_PHONE أعلى الملف أولاً.')));return;}final uri=Uri(scheme:'tel',path:phone);try{final ok=await launchUrl(uri,mode:LaunchMode.externalApplication);if(!ok&&mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('تعذر فتح تطبيق الاتصال.')));}catch(_){if(mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('تعذر فتح تطبيق الاتصال.')));}}
 String hourWord(int h)=>h==1?'ساعة':h==2?'ساعتان':(h>=3&&h<=10?'ساعات':'ساعة');
 String durationText(Duration d){final safe=d.isNegative?Duration.zero:d;final days=safe.inDays,h=safe.inHours.remainder(24),m=safe.inMinutes.remainder(60);if(days>0)return '$days يوم و ${hourWord(h)}';if(h==1)return 'ساعة و $m دقيقة';if(h>1)return '${h} ${hourWord(h)} و $m دقيقة';if(m>0)return '$m دقيقة';return 'أقل من دقيقة';}
 String shiftCountdown(DateTime start){final diff=start.difference(now);if(diff.isNegative)return 'موعد البداية';if(diff.inHours<24)return durationText(diff);return 'موعد الدوام: '+DateFormatHelper.dateTime(start);}
 @override void dispose(){WidgetsBinding.instance.removeObserver(this);sub?.cancel();gpsStatusSub?.cancel();heartbeat?.cancel();shiftTimer?.cancel();clock?.cancel();driverSocket?.dispose();bikeWheelController.dispose();super.dispose();}
 Widget _islandButton(String key,IconData icon,String label){final selected=islandFocus==key;return InkWell(borderRadius:BorderRadius.circular(12),onTap:()=>setState(()=>{islandFocus=key,islandExpanded=true}),child:Padding(padding:const EdgeInsets.symmetric(vertical:7,horizontal:3),child:Column(mainAxisSize:MainAxisSize.min,children:[Icon(icon,color:selected?orange:Colors.white,size:21),const SizedBox(height:4),Text(label,maxLines:1,style:TextStyle(color:Colors.white,fontSize:10,fontWeight:selected?FontWeight.bold:FontWeight.normal))])));}

 String _roadReportLabel(String category)=>switch(category){'pothole'=>'حفرة في الطريق','speed_bump'=>'مطب غير معلّم','damaged_road'=>'طريق متضرر','obstacle'=>'عائق على الطريق','congestion'=>'ازدحام مروري','accident'=>'حادث مروري','closed_road'=>'طريق مغلق',_=>'بلاغ طريق'};
 IconData _roadReportIcon(String category)=>switch(category){'pothole'=>Icons.warning_amber_rounded,'speed_bump'=>Icons.speed,'damaged_road'=>Icons.construction,'obstacle'=>Icons.block,'congestion'=>Icons.traffic,'accident'=>Icons.car_crash,'closed_road'=>Icons.do_not_disturb_on,_=>Icons.report_problem};
 Color _roadReportColor(String category)=>switch(category){'congestion'=>Colors.deepOrange,'accident'=>Colors.red,'closed_road'=>Colors.purple,'obstacle'=>Colors.brown,'damaged_road'=>Colors.deepOrangeAccent,_=>Colors.amber.shade800};
 Widget _driverActionCard({required IconData icon,required String title,required String subtitle,required Color color,required VoidCallback onTap})=>Material(color:Theme.of(context).brightness==Brightness.dark?const Color(0xff25354b):Colors.white,borderRadius:BorderRadius.circular(17),elevation:2,child:InkWell(borderRadius:BorderRadius.circular(17),onTap:onTap,child:Padding(padding:const EdgeInsets.symmetric(horizontal:10,vertical:13),child:Column(mainAxisSize:MainAxisSize.min,children:[Container(padding:const EdgeInsets.all(10),decoration:BoxDecoration(color:color.withOpacity(.12),borderRadius:BorderRadius.circular(13)),child:Icon(icon,color:color,size:25)),const SizedBox(height:7),Text(title,textAlign:TextAlign.center,style:const TextStyle(fontWeight:FontWeight.bold,fontSize:12)),const SizedBox(height:3),Text(subtitle,textAlign:TextAlign.center,maxLines:2,overflow:TextOverflow.ellipsis,style:TextStyle(fontSize:10,color:Theme.of(context).colorScheme.onSurfaceVariant))]))));
 @override Widget build(BuildContext c){final dark=Theme.of(c).brightness==Brightness.dark;final cardColor=dark?const Color(0xff1e293b):Colors.white;final primaryText=dark?const Color(0xffe2e8f0):navy;final secondaryText=dark?const Color(0xffcbd5e1):Colors.black54;final elapsed=shiftStart==null?Duration.zero:(now.isAfter(shiftStart!)?now.difference(shiftStart!):Duration.zero);final remaining=shiftEnd==null?Duration.zero:(shiftEnd!.isAfter(now)?shiftEnd!.difference(now):Duration.zero);final totalShift=shiftStart!=null&&shiftEnd!=null?shiftEnd!.difference(shiftStart!):Duration.zero;final progress=totalShift.inSeconds<=0?0.0:(elapsed.inSeconds/totalShift.inSeconds).clamp(0.0,1.0).toDouble();final center=current==null?const LatLng(33.3152,44.3661):LatLng(current!.latitude,current!.longitude);return Scaffold(
 drawer:Drawer(child:SafeArea(child:ListView(padding:EdgeInsets.zero,children:[
  UserAccountsDrawerHeader(decoration:const BoxDecoration(color:navy),accountName:Text((Api.user?['fullName']??'الموظف').toString()),accountEmail:const Text('إعدادات حساب TRKE1'),currentAccountPicture:const CircleAvatar(backgroundColor:orange,child:Icon(Icons.person,color:navy,size:30))),
  ListTile(leading:const Icon(Icons.notifications_active,color:blue),title:const Text('التنبيهات والأصوات'),subtitle:const Text('اختيار النغمة وكتم الصوت والإشعارات'),onTap:(){Navigator.pop(context);openSoundSettings();}),
  ListTile(leading:const Icon(Icons.language),title:const Text('اللغة'),onTap:(){Navigator.pop(context);toggleAppLanguage();}),
  ListTile(leading:const Icon(Icons.dark_mode),title:Text(appThemeMode.value==ThemeMode.dark?'الوضع النهاري':'الوضع الليلي'),onTap:(){Navigator.pop(context);toggleAppTheme();}),
  ListTile(leading:const Icon(Icons.fingerprint),title:const Text('البصمة والوجه'),onTap:(){Navigator.pop(context);manageBiometrics(context);}),
  ListTile(leading:const Icon(Icons.chat),title:const Text('محادثة الإدارة'),onTap:()async{Navigator.pop(context);setState(()=>unreadMessages=0);await Navigator.push(context,MaterialPageRoute(builder:(_)=>const ChatPage(otherName:'الإدارة')));await refreshUnreadMessages();}),
  const Divider(),
  ListTile(leading:const Icon(Icons.logout,color:Colors.red),title:const Text('تسجيل الخروج'),onTap:(){Navigator.pop(context);if(tracking){ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('لا يمكن تسجيل الخروج أثناء الدوام. أنهِ الدوام أولاً.')));}else logout(context);})
 ]))),
 appBar:AppBar(title:Text(Api.user?['role']=='employee'?'الرئيسية - الموظف':'الرئيسية - السائق'),actions:[
  IconButton(tooltip:'محادثات الموظفين',onPressed:()=>Navigator.push(context,MaterialPageRoute(builder:(_)=>const MessageContactsPage())),icon:const Icon(Icons.people_outline)),
  IconButton(tooltip:'محادثة مع الإدارة',onPressed:()async{setState(()=>unreadMessages=0);await Navigator.push(context,MaterialPageRoute(builder:(_)=>const ChatPage(otherName:'الإدارة')));await refreshUnreadMessages();},icon:Stack(clipBehavior:Clip.none,children:[
   const Icon(Icons.chat_bubble_outline),
   if(unreadMessages>0)Positioned(top:-7,right:-9,child:Container(padding:const EdgeInsets.symmetric(horizontal:5,vertical:2),decoration:const BoxDecoration(color:Colors.red,shape:BoxShape.circle),constraints:const BoxConstraints(minWidth:18,minHeight:18),child:Text(unreadMessages>99?'99+':'$unreadMessages',style:const TextStyle(color:Colors.white,fontSize:10,fontWeight:FontWeight.bold))))
  ])),
 ]),
 body:ListView(padding:const EdgeInsets.all(14),children:[
 AnimatedContainer(duration:const Duration(milliseconds:280),padding:const EdgeInsets.all(12),decoration:BoxDecoration(color:dark?const Color(0xff172b46):navy,borderRadius:BorderRadius.circular(22),boxShadow:[BoxShadow(color:Colors.black.withOpacity(.12),blurRadius:16,offset:const Offset(0,5))]),child:Column(children:[
  Row(children:[
   Expanded(child:_islandButton('gps',Icons.gps_fixed,'GPS')),
   Expanded(child:_islandButton('alerts',Icons.notifications_active,'التنبيهات')),
   Expanded(child:_islandButton('shift',Icons.timer_outlined,'الدوام')),
   Expanded(child:_islandButton('safety',Icons.health_and_safety,'السلامة')),
   IconButton(tooltip:islandExpanded?'تصغير الجزيرة':'توسيع الجزيرة',onPressed:()=>setState(()=>islandExpanded=!islandExpanded),icon:Icon(islandExpanded?Icons.keyboard_arrow_up:Icons.keyboard_arrow_down,color:Colors.white))
  ]),
  if(islandExpanded)...[
   const Divider(color:Colors.white24,height:12),
   AnimatedSwitcher(duration:const Duration(milliseconds:220),child:Padding(key:ValueKey(islandFocus),padding:const EdgeInsets.symmetric(vertical:5),child:Text(islandFocus=='gps'?(tracking?'GPS يعمل — يتم تحديث موقعك':'GPS متوقف أو بانتظار بدء الدوام'):islandFocus=='alerts'?(alertSoundEnabled?'صوت التنبيهات يعمل':'التنبيهات مكتومة'):islandFocus=='shift'?(activeShift?'الدوام جارٍ — مضى '+durationText(elapsed):scheduledShift?'دوامك مجدول':'لا يوجد دوام نشط'):'سلامتك أولويتنا — التزم بالسرعة واترك مسافة أمان',textAlign:TextAlign.center,style:const TextStyle(color:Colors.white,fontWeight:FontWeight.w600)))),
   if(islandFocus=='alerts')TextButton.icon(onPressed:openSoundSettings,icon:const Icon(Icons.tune,color:orange),label:const Text('إعدادات الصوت وتجربته',style:TextStyle(color:Colors.white))),
   if(islandFocus=='gps')TextButton.icon(onPressed:()=>_restoreAfterResume(),icon:const Icon(Icons.refresh,color:orange),label:const Text('تحديث الاتصال والموقع',style:TextStyle(color:Colors.white)))
  ]
 ])),
 const SizedBox(height:10),
 Container(padding:const EdgeInsets.symmetric(horizontal:14,vertical:12),decoration:BoxDecoration(color:dark?const Color(0xff25354b):const Color(0xfffff3e3),borderRadius:BorderRadius.circular(16),border:Border.all(color:orange.withOpacity(.25))),child:AnimatedSwitcher(duration:const Duration(milliseconds:350),child:Row(key:ValueKey(now.second~/8),children:[const Icon(Icons.health_and_safety,color:orange,size:26),const SizedBox(width:10),Expanded(child:Text(const ['سلامتك أولويتنا — قد بحذر','خفف السرعة عند التقاطعات','اترك مسافة أمان كافية','انتبه للطريق ولا تستخدم الهاتف أثناء القيادة'][((now.second~/8)%4)],textAlign:TextAlign.right,style:TextStyle(color:primaryText,fontWeight:FontWeight.bold)))]))),
 if(!networkConnected||!gpsEnabled)Container(margin:const EdgeInsets.only(bottom:12),padding:const EdgeInsets.all(12),decoration:BoxDecoration(color:!networkConnected?const Color(0xffffe4e6):const Color(0xffffedd5),borderRadius:BorderRadius.circular(12)),child:Row(children:[Icon(!networkConnected?Icons.wifi_off:Icons.gps_off,color:!networkConnected?Colors.red:Colors.deepOrange),const SizedBox(width:8),Expanded(child:Text(!networkConnected?'انقطع اتصال الإنترنت — سيُستأنف إرسال الموقع عند عودة الاتصال':'خدمة GPS متوقفة — فعّل الموقع لاستمرار التتبع',style:TextStyle(color:!networkConnected?Colors.red.shade900:Colors.deepOrange.shade900,fontWeight:FontWeight.bold),textAlign:TextAlign.right))])),
 Container(padding:const EdgeInsets.all(18),decoration:BoxDecoration(gradient:const LinearGradient(colors:[navy,Color(0xff164a87)]),borderRadius:BorderRadius.circular(20)),child:Row(children:[Column(children:[AnimatedScale(scale:speedKmh>1?1.07:1,duration:const Duration(milliseconds:250),child:const Icon(Icons.motorcycle,color:orange,size:48)),const SizedBox(height:2),Row(mainAxisSize:MainAxisSize.min,children:[RotationTransition(turns:bikeWheelController,child:const Icon(Icons.circle_outlined,color:Colors.white70,size:15)),const SizedBox(width:25),RotationTransition(turns:bikeWheelController,child:const Icon(Icons.circle_outlined,color:Colors.white70,size:15))])]),const SizedBox(width:12),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.end,children:[Text('أهلاً '+(Api.user?['fullName']??(Api.user?['role']=='employee'?'موظفنا':'سائقنا')).toString(),maxLines:2,softWrap:true,overflow:TextOverflow.visible,textAlign:TextAlign.right,style:const TextStyle(color:Colors.white,fontSize:22,fontWeight:FontWeight.bold)),Text(activeShift?'شفتك جارٍ الآن':scheduledShift?'شفتك مجدول':'لا يوجد شفت مجدول',style:const TextStyle(color:Colors.white70)),Text(speedKmh>1?'الدراجة متحركة':'الدراجة متوقفة',style:TextStyle(color:speedKmh>1?const Color(0xff86efac):const Color(0xfffca5a5),fontSize:16,fontWeight:FontWeight.w800))])),const SizedBox(width:10),Builder(builder:(ctx){final user=Api.user??{};final photo=(user['photo_url']??user['avatar_url']??user['image_url']??'').toString();final name=(user['fullName']??user['full_name']??'س').toString().trim();return CircleAvatar(radius:27,backgroundColor:Colors.white,child:photo.startsWith('http')?ClipOval(child:Image.network(photo,width:54,height:54,fit:BoxFit.cover,errorBuilder:(_,__,___)=>Center(child:Text(name.isEmpty?'س':name.characters.first,style:const TextStyle(color:navy,fontWeight:FontWeight.bold,fontSize:20))))):Text(name.isEmpty?'س':name.characters.first,style:const TextStyle(color:navy,fontWeight:FontWeight.bold,fontSize:20)));})])),
 const SizedBox(height:12),
 Row(children:[Expanded(child:OutlinedButton.icon(onPressed:openWhatsApp,icon:const Icon(Icons.chat,color:Color(0xff25D366)),label:const Text('فتح الواتساب'),style:OutlinedButton.styleFrom(foregroundColor:Color(0xff25D366)))),const SizedBox(width:10),Expanded(child:OutlinedButton.icon(onPressed:callManager,icon:const Icon(Icons.call),label:const Text('اتصال بالمدير')))]),
 const SizedBox(height:10),
 Row(children:[
  Expanded(child:FilledButton.icon(style:FilledButton.styleFrom(backgroundColor:Colors.red,foregroundColor:Colors.white,padding:const EdgeInsets.symmetric(vertical:13)),onPressed:sendEmergencyAlert,icon:const Icon(Icons.sos),label:const Text('استغاثة طارئة')))
 ]),

Text('موقعك المباشر على الخريطة',textAlign:TextAlign.right,style:TextStyle(fontSize:18,fontWeight:FontWeight.bold,color:primaryText)),const SizedBox(height:8),
  SizedBox(key:_driverMapKey,height:320,child:ClipRRect(borderRadius:BorderRadius.circular(16),child:Stack(children:[
   ml.MapLibreMap(options:ml.MapOptions(style:ml.MapStyle.url(trke1MapStyleUrl()),initCamera:ml.CameraUpdate.position(center:ml.Geographic(lon:center.longitude,lat:center.latitude),zoom:current==null?11:16),movements:const ml.MapMovements(pitch:false)),onMapCreated:(c){_driverMapController=c;_driverMapReady=true;if(current!=null)_followDriver(current!);},children:[
    ml.WidgetLayer(markers:[
     if(current!=null)ml.Marker(point:ml.Geographic(lon:current!.longitude,lat:current!.latitude),size:const Size(76,82),alignment:Alignment.bottomCenter,child:Column(mainAxisSize:MainAxisSize.min,children:[(Api.user?['role']=='employee'?const Icon(Icons.person_pin_circle,color:blue,size:42):Transform.rotate(angle:driverHeading*math.pi/180,child:const TrkeBike3D())),Container(padding:const EdgeInsets.symmetric(horizontal:6,vertical:2),decoration:BoxDecoration(color:navy,borderRadius:BorderRadius.circular(8),boxShadow:[BoxShadow(color:Colors.black26,blurRadius:4)]),child:const Text('موقعي',style:TextStyle(color:Colors.white,fontWeight:FontWeight.bold,fontSize:10)))])),
     ...roadReports.where((r)=>r['details'] is Map && r['details']['latitude'] is num && r['details']['longitude'] is num).map((r){final d=Map<String,dynamic>.from(r['details']);final category=(d['category']??'hazard').toString();final color=_roadReportColor(category);return ml.Marker(point:ml.Geographic(lon:(d['longitude'] as num).toDouble(),lat:(d['latitude'] as num).toDouble()),size:const Size.square(48),child:GestureDetector(onTap:()=>confirmRoadReport(r),child:Icon(_roadReportIcon(category),color:color,size:34)));})
    ]),
    const ml.SourceAttribution(),
   ]),
   Positioned(top:7,right:7,child:Material(color:Colors.white.withOpacity(.94),shape:const CircleBorder(),child:IconButton(tooltip:'تحديث بلاغات الطريق',onPressed:loadRoadReports,icon:const Icon(Icons.refresh,color:navy)))),
   Positioned(top:7,left:7,child:Material(color:Colors.white.withOpacity(.94),shape:const CircleBorder(),child:IconButton(tooltip:'تكبير الخريطة إلى ملء الشاشة',onPressed:()=>Navigator.push(context,MaterialPageRoute(builder:(_)=>_DriverFullMapPage(current:current,heading:driverHeading,reports:roadReports,onReport:sendRoadReport,onConfirm:confirmRoadReport))),icon:const Icon(Icons.fullscreen,color:navy)))),
   Positioned(left:12,bottom:12,child:Material(color:Colors.white.withOpacity(.97),shape:const CircleBorder(),elevation:6,child:PopupMenuButton<String>(tooltip:'بلاغات وتحذيرات الطريق',icon:const Padding(padding:EdgeInsets.all(10),child:Icon(Icons.warning_amber_rounded,color:Colors.deepOrange,size:30)),onSelected:sendRoadReport,itemBuilder:(_)=>const <PopupMenuEntry<String>>[
    PopupMenuItem(value:'congestion',child:ListTile(dense:true, leading:Icon(Icons.traffic,color:Colors.deepOrange),title:Text('ازدحام مروري'))),
    PopupMenuItem(value:'accident',child:ListTile(dense:true, leading:Icon(Icons.car_crash,color:Colors.red),title:Text('حادث مروري'))),
    PopupMenuItem(value:'pothole',child:ListTile(dense:true, leading:Icon(Icons.warning_amber_rounded,color:Colors.orange),title:Text('حفرة في الطريق'))),
    PopupMenuItem(value:'speed_bump',child:ListTile(dense:true, leading:Icon(Icons.speed,color:Colors.orange),title:Text('مطب غير معلّم'))),
    PopupMenuItem(value:'damaged_road',child:ListTile(dense:true, leading:Icon(Icons.construction,color:Colors.brown),title:Text('طريق متضرر'))),
    PopupMenuItem(value:'obstacle',child:ListTile(dense:true, leading:Icon(Icons.block,color:Colors.deepOrange),title:Text('عائق على الطريق'))),
    PopupMenuItem(value:'closed_road',child:ListTile(dense:true, leading:Icon(Icons.do_not_disturb_on,color:Colors.red),title:Text('طريق مغلق'))),
   ]))),
  ]))),
  if(current!=null)Card(color:cardColor,elevation:0,child:ListTile(leading:const Icon(Icons.location_on,color:orange),title:Text('آخر إحداثيات',style:TextStyle(color:primaryText)),subtitle:Text(current!.latitude.toStringAsFixed(5)+', '+current!.longitude.toStringAsFixed(5),textAlign:TextAlign.right,style:TextStyle(color:secondaryText)))),
 Padding(padding:const EdgeInsets.only(top:12),child:Text(tracking?'التتبع يعمل في الخلفية طوال مدة الشفت، مع إشعار دائم يوضح حالة الخدمة. بعد إنهاء الشفت يتوقف التتبع تماماً ولا يستمر إرسال موقعك.':'سيبدأ التتبع في الخلفية تلقائياً عند تفعيل GPS خلال الشفت، ويتوقف تماماً بعد إنهاء الشفت.',textAlign:TextAlign.center,style:TextStyle(color:secondaryText,fontSize:12,fontWeight:FontWeight.w600))),

 const SizedBox(height:12),
 if(shift==null||shift?['status']=='completed')Container(padding:const EdgeInsets.all(20),decoration:BoxDecoration(color:cardColor,borderRadius:BorderRadius.circular(20)),child:Column(children:[const Icon(Icons.event_busy,color:orange,size:42),const SizedBox(height:8),Text('لا يوجد دوام محدد حالياً',style:TextStyle(fontSize:18,fontWeight:FontWeight.bold,color:primaryText)),const SizedBox(height:5),Text('تواصل مع الإدارة لتحديد موعد بداية ونهاية دوامك.',textAlign:TextAlign.center,style:TextStyle(color:secondaryText)),const SizedBox(height:10),FilledButton.icon(onPressed:requestShift,icon:const Icon(Icons.send),label:const Text('طلب دوام جديد من الإدارة')),const SizedBox(height:6),OutlinedButton.icon(onPressed:()=>Navigator.push(context,MaterialPageRoute(builder:(_)=>const ChatPage(otherName:'الإدارة'))),icon:const Icon(Icons.chat),label:const Text('مراسلة الإدارة'))]))
 else Container(padding:const EdgeInsets.all(18),decoration:BoxDecoration(color:cardColor,borderRadius:BorderRadius.circular(20),border:Border.all(color:activeShift?Colors.green.withOpacity(.25):const Color(0xffe4eaf3))),child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
 Row(children:[Column(crossAxisAlignment:CrossAxisAlignment.end,children:[Text('جدول الدوام',style:TextStyle(fontSize:18,fontWeight:FontWeight.bold,color:primaryText)),Text(activeShift?'الدوام جارٍ':scheduledShift?'دوام مجدول':shift?['status']=='completed'?'دوام منتهٍ':'حالة الدوام',style:TextStyle(color:activeShift?Colors.green:orange,fontWeight:FontWeight.bold))]),const Spacer(),Container(padding:const EdgeInsets.all(10),decoration:BoxDecoration(color:activeShift?const Color(0xffe8f7ee):const Color(0xfffff3e3),borderRadius:BorderRadius.circular(13)),child:Icon(activeShift?Icons.work_history:Icons.schedule,color:activeShift?Colors.green:orange,size:25))]),
 const SizedBox(height:14),
 infoLine('وقت البداية',shiftStart==null?'--':DateFormatHelper.dateTime(shiftStart!),color:primaryText,labelColor:secondaryText),
 infoLine('وقت النهاية',shiftEnd==null?'--':DateFormatHelper.dateTime(shiftEnd!),color:primaryText,labelColor:secondaryText),
 if(activeShift)...[
 const SizedBox(height:10),ClipRRect(borderRadius:BorderRadius.circular(20),child:LinearProgressIndicator(value:progress,minHeight:10,backgroundColor:dark?const Color(0xff334155):const Color(0xffe8edf5),color:blue)),
 const SizedBox(height:8),Row(children:[Text('تقدم الشفت',style:TextStyle(color:secondaryText)),const Spacer(),Text('${(progress*100).round()}% من الدوام',style:const TextStyle(color:blue,fontWeight:FontWeight.bold))]),
 const Divider(height:22),infoLine('مضى على دوامك',durationText(elapsed),color:Colors.green,labelColor:secondaryText),infoLine('المتبقي',durationText(remaining),color:orange,labelColor:secondaryText)
 ] else if(scheduledShift&&shiftStart!=null)Padding(padding:const EdgeInsets.only(top:10),child:infoLine('يبدأ بعد',shiftCountdown(shiftStart!),color:blue))
 else if(shift?['status']=='completed')const Padding(padding:EdgeInsets.only(top:8),child:Text('انتهى هذا الدوام. تواصل مع الإدارة لتحديد دوام جديد.',textAlign:TextAlign.right,style:TextStyle(color:Colors.red,fontWeight:FontWeight.bold))),
 if(activeShift)Padding(padding:const EdgeInsets.only(top:14),child:FilledButton.icon(style:FilledButton.styleFrom(backgroundColor:Colors.red,foregroundColor:Colors.white),onPressed:ending?null:endShift,icon:ending?const SizedBox(width:18,height:18,child:CircularProgressIndicator(strokeWidth:2,color:Colors.white)):const Icon(Icons.stop_circle_outlined),label:Text(ending?'جارٍ إنهاء الشفت...':'إنهاء الشفت')))
 ])),
 const SizedBox(height:12),
 Container(
  padding: const EdgeInsets.all(18),
  decoration: BoxDecoration(color: cardColor, borderRadius: BorderRadius.circular(18)),
  child: Column(
   children: [
    Icon(tracking ? Icons.gps_fixed : Icons.gps_off, color: tracking ? Colors.green : orange, size: 48),
    Text(tracking ? 'أنت ترسل موقعك الآن' : 'خدمة GPS', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: primaryText)),
    Text(status, textAlign: TextAlign.center, style: TextStyle(color: secondaryText)),
    const SizedBox(height: 12),
    SizedBox(
     width: double.infinity,
     height: 50,
     child: FilledButton.icon(
      style: FilledButton.styleFrom(backgroundColor: orange, foregroundColor: navy),
      onPressed: busy || tracking || !activeShift ? null : toggle,
      icon: busy ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.gps_fixed),
      label: Text(busy ? 'يرجى الانتظار' : tracking ? 'GPS يعمل — لا يمكن إيقافه أثناء الشفت' : activeShift ? 'بدء GPS' : 'GPS متاح أثناء الشفت فقط'),
     ),
    ),
   ],
  ),
 ),
 const SizedBox(height: 12),
 Row(
  children: [
   Expanded(child: metric('المسافة منذ التشغيل', km.toStringAsFixed(2) + ' كم', Icons.route)),
   const SizedBox(width: 8),
   Expanded(
    child: Container(
     padding: const EdgeInsets.all(14),
     decoration: BoxDecoration(color: dark ? const Color(0xff273449) : Colors.white, borderRadius: BorderRadius.circular(18)),
     child: Column(
      children: [
       const Icon(Icons.my_location, color: blue, size: 24),
       Text(current == null ? '--' : current!.accuracy.toStringAsFixed(0) + ' م', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Theme.of(c).colorScheme.onSurface)),
       Text(
        current == null ? 'دقة GPS غير متاحة' : current!.accuracy < 10 ? 'ممتازة' : current!.accuracy <= 30 ? 'جيدة' : 'ضعيفة',
        textAlign: TextAlign.center,
        style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: current == null ? Theme.of(c).colorScheme.onSurfaceVariant : current!.accuracy < 10 ? Colors.green : current!.accuracy <= 30 ? Colors.amber.shade800 : Colors.red),
       ),
       const Text('دقة GPS', textAlign: TextAlign.center, style: TextStyle(color: Colors.grey, fontSize: 11)),
      ],
     ),
    ),
   ),
  ],
 ),
  ]));}
 Widget emptyShift(String t,String d)=>Container(padding:const EdgeInsets.all(16),decoration:BoxDecoration(color:Colors.white,borderRadius:BorderRadius.circular(16)),child:Column(children:[const Icon(Icons.event_busy,color:orange,size:36),Text(t,style:const TextStyle(fontWeight:FontWeight.bold,color:navy)),Text(d,textAlign:TextAlign.center,style:const TextStyle(color:Colors.black54))]));
 Widget infoLine(String label,String value,{Color color=navy,Color labelColor=Colors.black54})=>Padding(padding:const EdgeInsets.symmetric(vertical:4),child:Row(children:[Text(label,style:TextStyle(color:labelColor)),const Spacer(),Text(value,style:TextStyle(color:color,fontWeight:FontWeight.bold))]));
 Widget metric(String t,String v,IconData i){final dark=Theme.of(context).brightness==Brightness.dark;final colors=Theme.of(context).colorScheme;return Container(padding:const EdgeInsets.all(14),decoration:BoxDecoration(color:dark?const Color(0xff273449):Colors.white,borderRadius:BorderRadius.circular(18)),child:Column(children:[Icon(i,color:blue,size:24),Text(v,style:TextStyle(fontSize:18,fontWeight:FontWeight.bold,color:colors.onSurface)),Text(t,textAlign:TextAlign.center,style:TextStyle(color:colors.onSurfaceVariant,fontSize:11))]));}
}
class DateFormatHelper{static String time(DateTime d){final h=d.hour%12==0?12:d.hour%12;final period=d.hour<12?'صباحاً':'مساءً';return '$h:${d.minute.toString().padLeft(2,'0')} $period';}static String dateTime(DateTime d)=>d.year.toString()+'/'+d.month.toString().padLeft(2,'0')+'/'+d.day.toString().padLeft(2,'0')+'  '+time(d);}
