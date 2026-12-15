import 'dart:async';
import 'dart:io';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:excel/excel.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart' as p;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';
import 'package:intl/intl.dart';

// Set these with --dart-define. Never put the Supabase service_role key in an app.
const supabaseUrl = String.fromEnvironment('SUPABASE_URL');
const supabaseAnonKey = String.fromEnvironment('SUPABASE_ANON_KEY');
final supabase = Supabase.instance.client;
final ids = const Uuid();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (supabaseUrl.isNotEmpty && supabaseAnonKey.isNotEmpty) {
    await Supabase.initialize(url: supabaseUrl, anonKey: supabaseAnonKey);
  }
  await LocalStore.instance.open();
  runApp(const PaintInventoryApp());
}

class LocalStore {
  LocalStore._();
  static final instance = LocalStore._();
  late Database db;

  Future<void> open() async {
    final path = p.join(await getDatabasesPath(), 'paint_inventory.db');
    db = await openDatabase(path, version: 1, onCreate: (d, v) async {
      await d.execute('''CREATE TABLE paints(
        id TEXT PRIMARY KEY, name TEXT NOT NULL, code TEXT, paint_type TEXT NOT NULL,
        unit TEXT NOT NULL, opening_stock INTEGER NOT NULL, current_stock INTEGER NOT NULL,
        minimum_stock INTEGER NOT NULL, active INTEGER NOT NULL DEFAULT 1, updated_at TEXT
      )''');
      await d.execute('''CREATE TABLE transactions_local(
        id TEXT PRIMARY KEY, paint_id TEXT NOT NULL, paint_name TEXT NOT NULL,
        transaction_type TEXT NOT NULL, quantity INTEGER NOT NULL, transaction_at TEXT NOT NULL,
        purpose TEXT, supplier TEXT, remarks TEXT, status TEXT NOT NULL,
        created_by TEXT, synced_at TEXT
      )''');
      await d.execute('''CREATE TABLE sync_queue(
        client_tx_id TEXT PRIMARY KEY, payload TEXT NOT NULL, queued_at TEXT NOT NULL,
        attempts INTEGER NOT NULL DEFAULT 0, last_error TEXT
      )''');
      await d.execute('CREATE INDEX idx_local_tx_date ON transactions_local(transaction_at)');
    });
  }

  Future<List<Map<String, Object?>>> paints() => db.query('paints', where: 'active = 1', orderBy: 'paint_type, name');
  Future<List<Map<String, Object?>>> history() => db.query('transactions_local', orderBy: 'transaction_at DESC');
  Future<int> pendingCount() async => Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM sync_queue')) ?? 0;
  Future<void> saveLocalProfile(String id, String email, String role) async {
    await db.execute('CREATE TABLE IF NOT EXISTS local_profile(id TEXT PRIMARY KEY, email TEXT NOT NULL, role TEXT NOT NULL, saved_at TEXT NOT NULL)');
    await db.insert('local_profile', {'id':id,'email':email,'role':role,'saved_at':DateTime.now().toUtc().toIso8601String()}, conflictAlgorithm: ConflictAlgorithm.replace);
  }
  Future<Map<String,Object?>?> localProfile() async {
    await db.execute('CREATE TABLE IF NOT EXISTS local_profile(id TEXT PRIMARY KEY, email TEXT NOT NULL, role TEXT NOT NULL, saved_at TEXT NOT NULL)');
    final rows = await db.query('local_profile', limit:1);
    return rows.isEmpty ? null : rows.first;
  }

  Future<void> cachePaints(List<dynamic> rows) async {
    final batch = db.batch();
    for (final r in rows) {
      batch.insert('paints', {
        'id': r['id'], 'name': r['name'], 'code': r['code'], 'paint_type': r['paint_type'],
        'unit': r['unit'], 'opening_stock': r['opening_stock'], 'current_stock': r['current_stock'],
        'minimum_stock': r['minimum_stock'], 'active': r['active'] == true ? 1 : 0,
        'updated_at': r['updated_at'],
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  }

  Future<void> addLocalTransaction(Map<String, dynamic> tx) async {
    await db.transaction((t) async {
      await t.insert('transactions_local', tx, conflictAlgorithm: ConflictAlgorithm.replace);
      await t.insert('sync_queue', {
        'client_tx_id': tx['id'], 'payload': _encode(tx), 'queued_at': DateTime.now().toUtc().toIso8601String(),
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
      // Local stock is a provisional estimate only. Server confirmation is authoritative.
      final delta = tx['transaction_type'] == 'IN' ? tx['quantity'] as int : -(tx['quantity'] as int);
      await t.rawUpdate('UPDATE paints SET current_stock = current_stock + ? WHERE id = ?', [delta, tx['paint_id']]);
    });
  }

  Future<List<Map<String, Object?>>> queue() => db.query('sync_queue', orderBy: 'queued_at');
  Future<void> markSynced(String id, Map<String, dynamic> result) async {
    await db.transaction((t) async {
      await t.delete('sync_queue', where: 'client_tx_id = ?', whereArgs: [id]);
      await t.update('transactions_local', {
        'status': result['status'] ?? 'posted', 'synced_at': DateTime.now().toUtc().toIso8601String(),
      }, where: 'id = ?', whereArgs: [id]);
    });
  }
  Future<void> markFailed(String id, String error) async {
    await db.update('sync_queue', {'attempts': 1, 'last_error': error}, where: 'client_tx_id = ?', whereArgs: [id]);
  }
  Future<void> reconcileTransactions(List<dynamic> rows) async {
    final batch = db.batch();
    for (final r in rows) {
      batch.insert('transactions_local', {
        'id': r['client_tx_id'], 'paint_id': r['paint_id'], 'paint_name': r['paint_name'],
        'transaction_type': r['transaction_type'], 'quantity': r['quantity'],
        'transaction_at': r['transaction_at'], 'purpose': r['purpose'], 'supplier': r['supplier'],
        'remarks': r['remarks'], 'status': r['status'], 'created_by': r['created_by_email'],
        'synced_at': r['created_at'],
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  }
  String _encode(Map<String, dynamic> m) => m.entries.map((e) => '${Uri.encodeComponent(e.key)}=${Uri.encodeComponent('${e.value ?? ''}')}').join('&');
  Map<String, dynamic> decode(String s) => Map.fromEntries(s.split('&').where((x) => x.contains('=')).map((x) { final i=x.indexOf('='); return MapEntry(Uri.decodeComponent(x.substring(0,i)), Uri.decodeComponent(x.substring(i+1))); }));
}

class SyncService {
  static Future<void> sync() async {
    if (supabaseUrl.isEmpty || supabase.auth.currentUser == null) return;
    final connectivity = await Connectivity().checkConnectivity();
    if (connectivity.contains(ConnectivityResult.none)) return;
    // Connectivity is only a hint; every request is still guarded for real network errors.
    try {
      final paints = await supabase.from('paint_master').select().eq('active', true);
      await LocalStore.instance.cachePaints(paints);
      final pending = await LocalStore.instance.queue();
      for (final item in pending) {
        final tx = LocalStore.instance.decode(item['payload'] as String);
        try {
          final result = await supabase.rpc('post_inventory_transaction', params: {
            'p_client_tx_id': tx['id'], 'p_paint_id': tx['paint_id'],
            'p_transaction_type': tx['transaction_type'], 'p_quantity': int.parse(tx['quantity']),
            'p_transaction_at': tx['transaction_at'], 'p_purpose': tx['purpose'],
            'p_supplier': tx['supplier'], 'p_remarks': tx['remarks'],
          });
          if (result['status'] == 'posted' || result['status'] == 'rejected') {
            await LocalStore.instance.markSynced(tx['id'], Map<String, dynamic>.from(result));
          }
        } catch (e) {
          await LocalStore.instance.markFailed(tx['id'], e.toString());
          break;
        }
      }
      // Paginate to cache the complete server history for admin Excel export.
      const pageSize = 500;
      var offset = 0;
      while (true) {
        final page = await supabase.from('inventory_transactions').select()
            .order('created_at', ascending: false).range(offset, offset + pageSize - 1);
        await LocalStore.instance.reconcileTransactions(page);
        if (page.length < pageSize) break;
        offset += pageSize;
      }
      final latestPaints = await supabase.from('paint_master').select().eq('active', true);
      await LocalStore.instance.cachePaints(latestPaints);
    } catch (_) {
      // Keep local data available; user can retry sync later.
    }
  }
}

class PaintInventoryApp extends StatelessWidget {
  const PaintInventoryApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Facility Paint Inventory', debugShowCheckedModeBanner: false,
    theme: ThemeData(colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF174A75)), useMaterial3: true),
    home: const AuthGate(),
  );
}

class AuthGate extends StatefulWidget { const AuthGate({super.key}); @override State<AuthGate> createState() => _AuthGateState(); }
class _AuthGateState extends State<AuthGate> {
  final email = TextEditingController(), password = TextEditingController();
  bool loading = false;
  late Future<Map<String,Object?>?> cachedProfile;
  @override void initState(){super.initState(); cachedProfile=LocalStore.instance.localProfile();}
  @override
  Widget build(BuildContext context) {
    final user = supabaseUrl.isEmpty ? null : supabase.auth.currentUser;
    if (user != null) return const HomePage();
    return FutureBuilder<Map<String,Object?>?>(future: cachedProfile, builder:(context,snapshot){
      if(snapshot.connectionState==ConnectionState.waiting) return const Scaffold(body:Center(child:CircularProgressIndicator()));
      if(snapshot.data!=null) return const HomePage(); // previously authenticated device: local-only access until re-login/sync
      return Scaffold(body: Center(child: SingleChildScrollView(padding: const EdgeInsets.all(24), child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 420), child: Column(mainAxisSize: MainAxisSize.min, children: [
      const Icon(Icons.format_paint, size: 64), const SizedBox(height: 12), const Text('PAINT INVENTORY', style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold)), const Text('Facility Management'), const SizedBox(height: 28),
      TextField(controller: email, keyboardType: TextInputType.emailAddress, decoration: const InputDecoration(labelText: 'Email', border: OutlineInputBorder())), const SizedBox(height: 12),
      TextField(controller: password, obscureText: true, decoration: const InputDecoration(labelText: 'Password', border: OutlineInputBorder())), const SizedBox(height: 16),
      FilledButton(onPressed: loading ? null : () async { setState(() => loading=true); try { await supabase.auth.signInWithPassword(email: email.text.trim(), password: password.text); await SyncService.sync(); if (mounted) setState(() {}); } catch(e) { if(mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Login failed: $e'))); } finally { if(mounted) setState(() => loading=false); } }, child: Text(loading ? 'Please wait...' : 'Sign in')),
      const SizedBox(height: 12), const Text('First login requires internet. Previously cached inventory remains available offline after sign-in.', textAlign: TextAlign.center, style: TextStyle(fontSize: 12, color: Colors.grey)),
    ])))));
    });
  }
}

class HomePage extends StatefulWidget { const HomePage({super.key}); @override State<HomePage> createState() => _HomePageState(); }
class _HomePageState extends State<HomePage> {
  int tab = 0; bool syncing = false; int pending=0; String? offlineEmail; List<Map<String,Object?>> paints=[]; List<Map<String,Object?>> history=[]; String role='facility'; StreamSubscription<List<ConnectivityResult>>? networkSub;
  Future<void> refresh() async {
    paints=await LocalStore.instance.paints(); history=await LocalStore.instance.history();
    pending=await LocalStore.instance.pendingCount();
    try { final user=supabase.auth.currentUser; if(user!=null){ final profile=await supabase.from('profiles').select('role').eq('id',user.id).single(); role=profile['role']; offlineEmail=user.email; await LocalStore.instance.saveLocalProfile(user.id,user.email??'',role); } else { final cached=await LocalStore.instance.localProfile(); if(cached!=null){ role=cached['role'] as String; offlineEmail=cached['email'] as String; } } } catch (_) { final cached=await LocalStore.instance.localProfile(); if(cached!=null){ role=cached['role'] as String; offlineEmail=cached['email'] as String; } }
    if(mounted) setState((){});
  }
  @override void initState(){super.initState(); refresh(); networkSub=Connectivity().onConnectivityChanged.listen((results){ if(!results.contains(ConnectivityResult.none) && !syncing && supabase.auth.currentUser!=null){ doSync(); } });}
  @override void dispose(){networkSub?.cancel();super.dispose();}
  Future<void> doSync() async { setState(()=>syncing=true); await SyncService.sync(); await refresh(); if(mounted)setState(()=>syncing=false); }
  @override Widget build(BuildContext context) {
    final pages = [dashboard(), inventory(), historyPage()];
    return Scaffold(appBar: AppBar(title: const Text('Paint Inventory'), actions:[IconButton(onPressed: syncing?null:doSync, icon: syncing?const SizedBox(width:20,height:20,child:CircularProgressIndicator(strokeWidth:2)):const Icon(Icons.sync)), if(role=='admin') IconButton(onPressed: exportExcel, icon: const Icon(Icons.file_download))]),
      body: pages[tab], floatingActionButton: tab==0 || tab==1 ? FloatingActionButton.extended(onPressed: ()=>transactionDialog(), icon: const Icon(Icons.add), label: const Text('New Transaction')) : null,
      bottomNavigationBar: NavigationBar(selectedIndex:tab,onDestinationSelected:(v)=>setState(()=>tab=v),destinations:const [NavigationDestination(icon:Icon(Icons.dashboard),label:'Dashboard'),NavigationDestination(icon:Icon(Icons.inventory_2),label:'Inventory'),NavigationDestination(icon:Icon(Icons.history),label:'History')]),
    );
  }
  Widget dashboard(){ final total=paints.length; final empty=paints.where((x)=>(x['current_stock'] as int)<=0).length; final low=paints.where((x)=>(x['current_stock'] as int)>0 && (x['current_stock'] as int)<=(x['minimum_stock'] as int)).length; return RefreshIndicator(onRefresh:doSync,child:ListView(padding:const EdgeInsets.all(16),children:[Text('Welcome, ${supabase.auth.currentUser?.email ?? offlineEmail ?? 'Facility'}',style:Theme.of(context).textTheme.titleMedium),const SizedBox(height:16),Wrap(spacing:10,runSpacing:10,children:[metric('Paint types','$total',Icons.format_paint),metric('Out of stock','$empty',Icons.error_outline),metric('Low stock','$low',Icons.warning_amber)]),const SizedBox(height:20),Text('Low stock items',style:Theme.of(context).textTheme.titleLarge),...paints.where((x)=>(x['current_stock'] as int)<=(x['minimum_stock'] as int)).map(paintTile),const SizedBox(height:20),Text('Sync queue: $pending pending',style:const TextStyle(color:Colors.grey))])); }
  Widget metric(String label,String value,IconData icon)=>SizedBox(width:MediaQuery.of(context).size.width/2-22,child:Card(child:Padding(padding:const EdgeInsets.all(16),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Icon(icon),Text(value,style:const TextStyle(fontSize:26,fontWeight:FontWeight.bold)),Text(label)]))));
  Widget inventory()=>ListView(padding:const EdgeInsets.all(12),children:[for(final group in ['OIL BASE','WATER BASE']) ...[Padding(padding:const EdgeInsets.all(8),child:Text(group,style:const TextStyle(fontWeight:FontWeight.bold))),...paints.where((x)=>x['paint_type']==group).map(paintTile)]]);
  Widget paintTile(Map<String,Object?> x){final qty=x['current_stock'] as int; final min=x['minimum_stock'] as int; final status=qty==0?'OUT OF STOCK':qty<=min?'LOW STOCK':'AVAILABLE'; return Card(child:ListTile(title:Text(x['name'] as String),subtitle:Text('${x['code']??'-'} · $status'),trailing:Text('$qty ${x['unit']}',style:const TextStyle(fontWeight:FontWeight.bold))));}
  Widget historyPage()=>ListView(padding:const EdgeInsets.all(12),children:[for(final x in history) Card(child:ListTile(title:Text('${x['paint_name']}'),subtitle:Text('${x['transaction_at']} · ${x['status']}'),trailing:Text('${x['transaction_type']=='IN'?'+':'-'}${x['quantity']}')))]);
  Future<void> transactionDialog() async {
    if(paints.isEmpty){ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('No cached paint data. Connect and sync first.')));return;}
    String type='OUT'; String? paintId=paints.first['id'] as String; final qty=TextEditingController(); final purpose=TextEditingController(); final supplier=TextEditingController(); final remarks=TextEditingController();
    await showDialog(context:context,builder:(ctx)=>StatefulBuilder(builder:(ctx,setD)=>AlertDialog(title:const Text('New transaction'),content:SingleChildScrollView(child:Column(mainAxisSize:MainAxisSize.min,children:[DropdownButtonFormField<String>(value:type,items:const [DropdownMenuItem(value:'IN',child:Text('Stock IN')),DropdownMenuItem(value:'OUT',child:Text('Stock OUT'))],onChanged:(v)=>setD(()=>type=v!)),DropdownButtonFormField<String>(value:paintId,items:paints.map((x)=>DropdownMenuItem(value:x['id'] as String,child:Text(x['name'] as String))).toList(),onChanged:(v)=>setD(()=>paintId=v)),TextField(controller:qty,keyboardType:TextInputType.number,decoration:const InputDecoration(labelText:'Quantity')),if(type=='OUT')TextField(controller:purpose,decoration:const InputDecoration(labelText:'Purpose')),if(type=='IN')TextField(controller:supplier,decoration:const InputDecoration(labelText:'Supplier')),TextField(controller:remarks,decoration:const InputDecoration(labelText:'Remarks'))])),actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('Cancel')),FilledButton(onPressed:()async{final n=int.tryParse(qty.text); final paint=paints.firstWhere((x)=>x['id']==paintId); if(n==null||n<=0){return;} if(type=='OUT' && n>(paint['current_stock'] as int)){ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('Quantity exceeds locally available stock.')));return;} final id=ids.v4(); final tx={'id':id,'paint_id':paintId!,'paint_name':paint['name'],'transaction_type':type,'quantity':n,'transaction_at':DateTime.now().toUtc().toIso8601String(),'purpose':purpose.text,'supplier':supplier.text,'remarks':remarks.text,'status':'pending_sync','created_by':supabase.auth.currentUser?.email??'offline-user','synced_at':null}; await LocalStore.instance.addLocalTransaction(tx); if(ctx.mounted)Navigator.pop(ctx); await refresh(); if(mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('Saved locally. Will sync when internet is available.')));},child:const Text('Save'))]));
  }
  Future<void> exportExcel() async {
    if(role!='admin')return;
    final book=Excel.createExcel(); final stock=book['Stock Summary'];
    stock.appendRow(['Paint','Code','Type','Unit','Opening','Current','Minimum','Status']);
    for(final x in paints){final q=x['current_stock'] as int;final m=x['minimum_stock'] as int;stock.appendRow([TextCellValue('${x['name']}'),TextCellValue('${x['code']??''}'),TextCellValue('${x['paint_type']}'),TextCellValue('${x['unit']}'),IntCellValue(x['opening_stock'] as int),IntCellValue(q),IntCellValue(m),TextCellValue(q==0?'OUT OF STOCK':q<=m?'LOW STOCK':'AVAILABLE')]);}
    final hist=book['Transaction History']; hist.appendRow(['Transaction ID','Date','Paint','Type','Quantity','User','Purpose','Supplier','Remarks','Status']);
    for(final x in history){hist.appendRow([TextCellValue('${x['id']}'),TextCellValue('${x['transaction_at']}'),TextCellValue('${x['paint_name']}'),TextCellValue('${x['transaction_type']}'),IntCellValue(x['quantity'] as int),TextCellValue('${x['created_by']??''}'),TextCellValue('${x['purpose']??''}'),TextCellValue('${x['supplier']??''}'),TextCellValue('${x['remarks']??''}'),TextCellValue('${x['status']}')]);}
    final bytes=book.encode(); if(bytes==null)return; final dir=await getTemporaryDirectory(); final file=File('${dir.path}/Paint_Inventory_${DateFormat('yyyyMMdd_HHmm').format(DateTime.now())}.xlsx'); await file.writeAsBytes(bytes,flush:true); await Share.shareXFiles([XFile(file.path)],text:'Facility Paint Inventory Report');
  }
}
