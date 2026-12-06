import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:socket_io_client/socket_io_client.dart' as io;

const apiBase = String.fromEnvironment('API_URL', defaultValue: 'https://YOUR-RAILWAY-DOMAIN');
void main() => runApp(const TRKE1App());

class TRKE1App extends StatelessWidget {
  const TRKE1App({super.key});
  @override Widget build(BuildContext context) => MaterialApp(
    title: 'TRKE1', debugShowCheckedModeBanner: false,
    theme: ThemeData(colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xff176b87)), useMaterial3: true),
    home: const LoginPage(),
  );
}

class Api {
  static String? token;
  static Map<String,dynamic>? user;
  static Map<String,String> get headers => {'Content-Type':'application/json', if(token!=null)'Authorization':'Bearer $token'};
  static Future<Map<String,dynamic>> post(String path, Map<String,dynamic> data) async {
    final r=await http.post(Uri.parse('$apiBase$path'),headers:headers,body:jsonEncode(data));
    final body=jsonDecode(r.body) as Map<String,dynamic>;
    if(r.statusCode>=400) throw Exception(body['error'] ?? 'تعذر تنفيذ الطلب');
    return body;
  }
  static Future<Map<String,dynamic>> get(String path) async {
    final r=await http.get(Uri.parse('$apiBase$path'),headers:headers);
    final body=jsonDecode(r.body) as Map<String,dynamic>;
    if(r.statusCode>=400) throw Exception(body['error'] ?? 'تعذر جلب البيانات');
    return body;
  }
}

class LoginPage extends StatefulWidget { const LoginPage({super.key}); @override State<LoginPage> createState()=>_LoginPageState(); }
class _LoginPageState extends State<LoginPage> {
  final username=TextEditingController(), password=TextEditingController(); bool busy=false; String? error;
  Future<void> login() async {
    setState(()=>{busy=true,error=null});
    try {
      final data=await Api.post('/auth/login',{'username':username.text.trim(),'password':password.text});
      Api.token=data['token']; Api.user=Map<String,dynamic>.from(data['user']);
      if(!mounted)return;
      Navigator.pushReplacement(context,MaterialPageRoute(builder:(_)=>Api.user!['role']=='manager'?const ManagerPage():const DriverPage()));
    } catch(e) { setState(()=>error=e.toString().replaceFirst('Exception: ','')); }
    finally { if(mounted)setState(()=>busy=false); }
  }
  @override Widget build(BuildContext context)=>Scaffold(body:Center(child:ConstrainedBox(constraints:const BoxConstraints(maxWidth:420),child:Padding(padding:const EdgeInsets.all(24),child:Column(mainAxisSize:MainAxisSize.min,children:[
    const Icon(Icons.local_shipping,size:64,color:Color(0xff176b87)),const SizedBox(height:12),
    const Text('TRKE1',style:TextStyle(fontSize:30,fontWeight:FontWeight.bold)),const Text('إدارة وتتبع التوصيل'),
    const SizedBox(height:28),TextField(controller:username,decoration:const InputDecoration(labelText:'اسم المستخدم',border:OutlineInputBorder())),
    const SizedBox(height:12),TextField(controller:password,obscureText:true,decoration:const InputDecoration(labelText:'كلمة المرور',border:OutlineInputBorder())),
    if(error!=null) Padding(padding:const EdgeInsets.all(8),child:Text(error!,style:const TextStyle(color:Colors.red))),
    const SizedBox(height:12),SizedBox(width:double.infinity,child:FilledButton(onPressed:busy?null:login,child:Text(busy?'جارٍ الدخول...':'تسجيل الدخول')))
  ])))));
}

class ManagerPage extends StatefulWidget { const ManagerPage({super.key}); @override State<ManagerPage> createState()=>_ManagerPageState(); }
class _ManagerPageState extends State<ManagerPage> {
  List<dynamic> drivers=[]; List<dynamic> locations=[]; String? error; Timer? timer;
  @override void initState(){super.initState();load();timer=Timer.periodic(const Duration(seconds:10),(_)=>load());}
  @override void dispose(){timer?.cancel();super.dispose();}
  Future<void> load() async { try { final d=await Api.get('/drivers'); final l=await Api.get('/locations/latest'); if(mounted)setState(()=>{drivers=d['drivers'],locations=l['locations'],error=null}); } catch(e){if(mounted)setState(()=>error=e.toString());} }
  Future<void> addDriver() async {
    final name=TextEditingController(), user=TextEditingController(), pass=TextEditingController();
    final ok=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(title:const Text('إضافة سائق'),content:Column(mainAxisSize:MainAxisSize.min,children:[
      TextField(controller:name,decoration:const InputDecoration(labelText:'الاسم الكامل')),
      TextField(controller:user,decoration:const InputDecoration(labelText:'اسم المستخدم')),
      TextField(controller:pass,decoration:const InputDecoration(labelText:'كلمة المرور (8 أحرف على الأقل)')),
    ]),actions:[TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('إلغاء')),FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('إنشاء'))]));
    if(ok==true){try{await Api.post('/drivers',{'fullName':name.text,'username':user.text,'password':pass.text});await load();}catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(e.toString())));}}
  }
  @override Widget build(BuildContext context)=>Scaffold(appBar:AppBar(title:const Text('لوحة المدير')),floatingActionButton:FloatingActionButton.extended(onPressed:addDriver,icon:const Icon(Icons.person_add),label:const Text('إضافة سائق')),body:RefreshIndicator(onRefresh:load,child:ListView(padding:const EdgeInsets.all(16),children:[
    Text('السائقون: ${drivers.length}',style:Theme.of(context).textTheme.titleLarge),
    if(error!=null)Text(error!,style:const TextStyle(color:Colors.red)),
    ...drivers.map((d){final loc=locations.cast<dynamic>().where((x)=>x['driver_id'].toString()==d['id'].toString()).isEmpty ? null : locations.cast<dynamic>().firstWhere((x)=>x['driver_id'].toString()==d['id'].toString());return Card(child:ListTile(title:Text(d['full_name']),subtitle:Text(loc==null?'لم يرسل موقعاً بعد':'${loc['latitude']}, ${loc['longitude']}\nآخر تحديث: ${loc['recorded_at']}'),isThreeLine:true,trailing:Icon(d['active']==true?Icons.circle:Icons.pause_circle,color:d['active']==true?Colors.green:Colors.grey)));})
  ])));
}

class DriverPage extends StatefulWidget { const DriverPage({super.key}); @override State<DriverPage> createState()=>_DriverPageState(); }
class _DriverPageState extends State<DriverPage> {
  StreamSubscription<Position>? subscription; bool tracking=false; String status='التتبع متوقف'; double sentKm=0; Position? previous;
  Future<void> toggle() async {
    if(tracking){await subscription?.cancel();setState(()=>{tracking=false,status='تم إيقاف التتبع'});return;}
    var permission=await Geolocator.checkPermission();
    if(permission==LocationPermission.denied)permission=await Geolocator.requestPermission();
    if(permission==LocationPermission.denied||permission==LocationPermission.deniedForever){setState(()=>status='يرجى السماح بالوصول للموقع');return;}
    if(!await Geolocator.isLocationServiceEnabled()){setState(()=>status='فعّل خدمة GPS');return;}
    setState(()=>{tracking=true,status='التتبع يعمل'});
    subscription=Geolocator.getPositionStream(locationSettings:const LocationSettings(accuracy:LocationAccuracy.high,distanceFilter:20)).listen((p) async {
      try {
        await Api.post('/locations',{'latitude':p.latitude,'longitude':p.longitude,'accuracy':p.accuracy});
        if(previous!=null)sentKm+=Geolocator.distanceBetween(previous!.latitude,previous!.longitude,p.latitude,p.longitude)/1000;
        previous=p;if(mounted)setState(()=>status='آخر إرسال: ${TimeOfDay.now().format(context)}');
      } catch(e){if(mounted)setState(()=>status=e.toString());}
    });
  }
  @override void dispose(){subscription?.cancel();super.dispose();}
  @override Widget build(BuildContext context)=>Scaffold(appBar:AppBar(title:const Text('لوحة السائق')),body:Center(child:Padding(padding:const EdgeInsets.all(24),child:Column(mainAxisSize:MainAxisSize.min,children:[
    const Icon(Icons.my_location,size:72,color:Color(0xff176b87)),Text(status,textAlign:TextAlign.center),
    const SizedBox(height:12),Text('المسافة منذ تشغيل التطبيق: ${sentKm.toStringAsFixed(2)} كم',style:Theme.of(context).textTheme.titleMedium),
    const SizedBox(height:24),FilledButton.icon(onPressed:toggle,icon:Icon(tracking?Icons.stop:Icons.play_arrow),label:Text(tracking?'إيقاف التتبع':'بدء التتبع'))
  ]))));
}
