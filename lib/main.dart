import 'dart:io';
import 'dart:convert';
import 'package:flutter/foundation.dart'
    show kIsWeb, defaultTargetPlatform, TargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:fl_chart/fl_chart.dart';
import 'package:http/http.dart' as http;
import 'package:intl/intl.dart';
import 'package:image_picker/image_picker.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:local_auth/local_auth.dart';
import 'package:supabase_flutter/supabase_flutter.dart' hide User;
import 'package:firebase_core/firebase_core.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:google_sign_in/google_sign_in.dart' as gsign;

import 'firebase_options.dart';

bool _googleSignInInitialized = false;

/// Garantiza [Firebase.apps] antes de usar Auth/Firestore (evita caer en Supabase por apps vacío).
Future<void> ensureFirebaseInitialized() async {
  if (!firebaseOptionsConfigured) return;
  if (Firebase.apps.isNotEmpty) return;
  try {
    await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
  } catch (e, st) {
    debugPrint('ensureFirebaseInitialized: $e\n$st');
  }
}

/// Con [firebase_options.dart] válido, login/registro no usan Supabase (solo Firebase Auth).
bool get useFirebasePrimaryAuth => firebaseOptionsConfigured;

String? get currentAuthUserEmail {
  if (useFirebasePrimaryAuth) {
    return FirebaseAuth.instance.currentUser?.email;
  }
  try {
    return Supabase.instance.client.auth.currentUser?.email;
  } catch (_) {
    return null;
  }
}

final LocalAuthentication _localAuth = LocalAuthentication();

/// Misma cuenta que Supabase: permite usar reglas de Firestore con `request.auth.uid`.
Future<void> ensureFirebaseSessionForUser(String email, String password) async {
  if (!firebaseOptionsConfigured) return;
  await ensureFirebaseInitialized();
  if (Firebase.apps.isEmpty) return;
  try {
    await FirebaseAuth.instance.signInWithEmailAndPassword(email: email, password: password);
  } on FirebaseAuthException catch (e) {
    if (e.code == 'user-not-found' || e.code == 'invalid-credential') {
      try {
        final cred = await FirebaseAuth.instance.createUserWithEmailAndPassword(email: email, password: password);
        if (cred.user != null) {
          await FirebaseFirestore.instance.collection('users').doc(cred.user!.uid).set({
            'email': email,
            'full_name': 'Usuario NUSETOS',
            'is_active': true,
            'createdAt': FieldValue.serverTimestamp(),
          }, SetOptions(merge: true));
        }
      } catch (e2) {
        debugPrint('Firebase crear cuenta en login: $e2');
      }
    } else {
      debugPrint('Firebase Auth: ${e.code} ${e.message}');
    }
  } catch (e) {
    debugPrint('Firebase Auth: $e');
  }
}

class MyHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return super.createHttpClient(context)
      ..badCertificateCallback = (X509Certificate cert, String host, int port) => true;
  }
}

// --- BCV SERVICE ---
class BcvService {
  static double currentRate = 0.0;
  static bool isLoading = false;

  static Future<bool> fetchRate() async {
    print('DolarApi: Iniciando carga...');
    isLoading = true;
    try {
      final response = await http.get(Uri.parse('https://ve.dolarapi.com/v1/dolares/oficial')).timeout(const Duration(seconds: 15));
      if (response.statusCode == 200) {
        final data = json.decode(response.body);
        currentRate = (data['promedio'] as num).toDouble();
        print('DolarApi: Tasa obtenida -> $currentRate');
        return true;
      } else {
        print('DolarApi: Error de servidor ${response.statusCode}');
        return false;
      }
    } catch (e) {
      print('DolarApi: Error de conexión $e');
      return false;
    } finally {
      isLoading = false;
    }
  }
}

Future<bool> _authenticateUser(BuildContext context) async {
  bool canAuth = await _localAuth.canCheckBiometrics || await _localAuth.isDeviceSupported();
  bool authenticated = false;
  
  if (canAuth) {
    try {
      authenticated = await _localAuth.authenticate(
        localizedReason: 'Autentíquese para editar el inventario',
      );
    } catch (e) {
      debugPrint('Auth Error: $e');
    }
  }

  if (!authenticated) {
    authenticated = await _showManualPasswordDialog(context);
  }
  return authenticated;
}

Future<bool> _showManualPasswordDialog(BuildContext context) async {
  String inputPass = "";
  bool obscure = true;
  return await showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setStateModal) {
        return AlertDialog(
          backgroundColor: const Color(0xFF1E1E1E),
          title: buildDialogTitle(ctx, 'Seguridad NUSETOS'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('Ingrese contraseña maestra:', style: TextStyle(color: Colors.white70)),
              const SizedBox(height: 16),
              TextField(
                obscureText: obscure,
                decoration: InputDecoration(
                  labelText: 'Contraseña', 
                  border: const OutlineInputBorder(),
                  suffixIcon: IconButton(
                    icon: Icon(obscure ? Icons.visibility_off : Icons.visibility, color: Colors.grey),
                    onPressed: () => setStateModal(() => obscure = !obscure),
                  ),
                ),
                onChanged: (v) => inputPass = v,
              ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancelar')),
            ElevatedButton(
              onPressed: () => Navigator.pop(ctx, inputPass == 'admin0208*'),
              style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF007BFF)),
              child: const Text('Validar'),
            ),
          ],
        );
      }
    ),
  ) ?? false;
}

// --- DATA MODELS ---

class Product {
  final String id;
  String name;
  double price;
  String priceCurrency;
  double cost;
  String costCurrency;
  String unit;
  String category;
  IconData icon;
  String? imagePath;
  double stock; 
  double minStock;
  bool isArchived; // Para ocultar del catálogo sin perder historial si hay stock
  double saleQuantity; // Cantidad estándar por venta (ej. 300gr)
  double targetPrice; // Precio total objetivo por el lote (ej. 12$)
  double batchQuantity; // Cantidad total del lote para la meta (ej. 5000gr)

  Product({
    required this.id,
    required this.name,
    required this.price,
    this.priceCurrency = '\$',
    this.cost = 0.0,
    this.costCurrency = '\$',
    required this.unit,
    this.category = 'Otros',
    required this.icon,
    this.imagePath,
    this.stock = 0.0,
    this.minStock = 1.0,
    this.isArchived = false,
    this.saleQuantity = 1.0,
    this.targetPrice = 0.0,
    this.batchQuantity = 0.0,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'price': price,
        'priceCurrency': priceCurrency,
        'cost': cost,
        'costCurrency': costCurrency,
        'unit': unit,
        'category': category,
        'iconCodePoint': icon.codePoint,
        'imagePath': imagePath,
        'stock': stock,
        'minStock': minStock,
        'isArchived': isArchived,
        'saleQuantity': saleQuantity,
        'targetPrice': targetPrice,
        'batchQuantity': batchQuantity,
      };

  factory Product.fromJson(Map<String, dynamic> json) => Product(
        id: json['id'],
        name: json['name'],
        price: json['price'],
        priceCurrency: json['priceCurrency'] ?? '\$',
        cost: json['cost']?.toDouble() ?? 0.0,
        costCurrency: json['costCurrency'] ?? '\$',
        unit: json['unit'] ?? 'U',
        category: json['category'] ?? 'Otros',
        icon: IconData(json['iconCodePoint'], fontFamily: 'MaterialIcons'),
        imagePath: json['imagePath'],
        stock: json['stock']?.toDouble() ?? 0.0,
        minStock: json['minStock']?.toDouble() ?? 1.0,
        isArchived: json['isArchived'] ?? false,
        saleQuantity: json['saleQuantity']?.toDouble() ?? 1.0,
        targetPrice: json['targetPrice']?.toDouble() ?? 0.0,
        batchQuantity: json['batchQuantity']?.toDouble() ?? 0.0,
      );

  Map<String, dynamic> toSupabase() => {
    'id': id,
    'name': name,
    'price': price,
    'price_currency': priceCurrency,
    'cost': cost,
    'cost_currency': costCurrency,
    'unit': unit,
    'category': category,
    'icon_code_point': icon.codePoint,
    'image_path': imagePath,
    'stock': stock,
    'min_stock': minStock,
    'is_archived': isArchived,
    'sale_quantity': saleQuantity,
    'target_price': targetPrice,
    'batch_quantity': batchQuantity,
  };
}

class PaymentRecord {
  double amount;
  DateTime date;
  PaymentRecord(this.amount, this.date);

  Map<String, dynamic> toJson() => {
        'amount': amount,
        'date': date.toIso8601String(),
      };

  factory PaymentRecord.fromJson(Map<String, dynamic> json) => PaymentRecord(
        json['amount'],
        DateTime.parse(json['date']),
      );
}

class ClientTransaction {
  final String id;
  final String clientName;
  final String? phoneNumber;
  final Product product;
  final double quantity;
  final double pricePerUnit;
  List<PaymentRecord> payments;
  final DateTime date;
  DateTime? dueDate;
  bool isArchived;

  ClientTransaction({
    required this.id,
    required this.clientName,
    this.phoneNumber,
    required this.product,
    required this.quantity,
    required this.pricePerUnit,
    required this.payments,
    required this.date,
    this.dueDate,
    this.isArchived = false,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'clientName': clientName,
        'phoneNumber': phoneNumber,
        'product': product.toJson(),
        'quantity': quantity,
        'pricePerUnit': pricePerUnit,
        'payments': payments.map((p) => p.toJson()).toList(),
        'date': date.toIso8601String(),
        'dueDate': dueDate?.toIso8601String(),
        'isArchived': isArchived,
      };

  factory ClientTransaction.fromJson(Map<String, dynamic> json) => ClientTransaction(
        id: json['id'],
        clientName: json['clientName'],
        phoneNumber: json['phoneNumber'],
        product: Product.fromJson(json['product']),
        quantity: json['quantity'],
        pricePerUnit: json['pricePerUnit'],
        payments: (json['payments'] as List).map((p) => PaymentRecord.fromJson(p)).toList(),
        date: DateTime.parse(json['date']),
        dueDate: json['dueDate'] != null ? DateTime.parse(json['dueDate']) : null,
        isArchived: json['isArchived'] ?? false,
      );

  double get total => quantity * pricePerUnit;
  double get amountPaid => payments.fold(0, (sum, p) => sum + p.amount);
  double get balance => total - amountPaid;
  bool get isPaid => balance <= 0;

  // Método para convertir a Map para Supabase
  Map<String, dynamic> toSupabase() => {
    'id': id,
    'client_name': clientName,
    'phone_number': phoneNumber,
    'product_json': product.toJson(),
    'quantity': quantity,
    'price_per_unit': pricePerUnit,
    'date': date.toIso8601String(),
    'due_date': dueDate?.toIso8601String(),
    'is_archived': isArchived,
  };
}

class Purchase {
  final String id;
  final String? productId;
  final String productName;
  final double amount; // Total pagado
  final double costPerUnit;
  final String costCurrency;
  final double quantity;
  final String unit;
  final String? provider;
  final DateTime date;

  Purchase({
    required this.id,
    this.productId,
    required this.productName,
    required this.amount,
    required this.costPerUnit,
    this.costCurrency = '\$',
    required this.quantity,
    required this.unit,
    this.provider,
    required this.date,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'productId': productId,
        'productName': productName,
        'amount': amount,
        'costPerUnit': costPerUnit,
        'costCurrency': costCurrency,
        'quantity': quantity,
        'unit': unit,
        'provider': provider,
        'date': date.toIso8601String(),
      };

  factory Purchase.fromJson(Map<String, dynamic> json) => Purchase(
        id: json['id'],
        productId: json['productId'],
        productName: json['productName'],
        amount: json['amount']?.toDouble() ?? 0.0,
        costPerUnit: json['costPerUnit']?.toDouble() ?? 0.0,
        costCurrency: json['costCurrency'] ?? '\$',
        quantity: json['quantity']?.toDouble() ?? 0.0,
        unit: json['unit'] ?? 'U',
        provider: json['provider'],
        date: DateTime.parse(json['date']),
  );
}

class Note {
  String id;
  String title;
  String content;
  DateTime date;
  Color color;

  Note({
    required this.id,
    required this.title,
    required this.content,
    required this.date,
    required this.color,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'content': content,
        'date': date.toIso8601String(),
        'color': color.value,
      };

  factory Note.fromJson(Map<String, dynamic> json) => Note(
        id: json['id'],
        title: json['title'],
        content: json['content'],
        date: DateTime.parse(json['date']),
        color: Color(json['color'] ?? 0xFF1E1E1E),
      );
}

// --- GLOBAL STATE (MOCKUP) ---

class AppState extends ChangeNotifier {
  double initialCapital = 0.0;
  bool isAuthenticated = false;
  String selectedPeriod = 'Todo'; // 'Hoy', 'Semana', 'Mes', 'Todo'
  
  List<Product> products = [];
  List<ClientTransaction> transactions = [];
  List<Note> notes = [];
  List<Purchase> purchases = [];
  String? currentUserId;

  AppState() {
    _initSession();
  }

  Future<void> _initSession() async {
    if (useFirebasePrimaryAuth) {
      await ensureFirebaseInitialized();
      final u = FirebaseAuth.instance.currentUser;
      if (u != null) {
        isAuthenticated = true;
        currentUserId = u.uid;
        _loadData(); // Carga asíncrona no bloqueante
      }
      return;
    }
    try {
      final session = Supabase.instance.client.auth.currentSession;
      if (session != null) {
        isAuthenticated = true;
        currentUserId = session.user.id;
        _loadData(); // Carga asíncrona no bloqueante
      }
    } catch (e) {
      debugPrint('_initSession Supabase: $e');
    }
  }

  Future<void> _loadData() async {
    if (currentUserId == null) return;
    final prefs = await SharedPreferences.getInstance();
    final String uid = currentUserId!;
    
    final String email = useFirebasePrimaryAuth
        ? (FirebaseAuth.instance.currentUser?.email ?? '')
        : (Supabase.instance.client.auth.currentUser?.email ?? '');
    
    String uKey(String key) => '${uid}_$key';

    // Cargar datos locales rápidamente
    initialCapital = prefs.getDouble(uKey('initialCapital')) ?? 0.0;
    
    final prodsStr = prefs.getString(uKey('products'));
    if (prodsStr != null) {
      products = (json.decode(prodsStr) as List).map((i) => Product.fromJson(i)).toList();
    } else {
      products = [];
    }

    final notesStr = prefs.getString(uKey('notes'));
    if (notesStr != null) {
      notes = (json.decode(notesStr) as List).map((i) => Note.fromJson(i)).toList();
    } else {
      notes = [];
    }

    final txsStr = prefs.getString(uKey('transactions'));
    if (txsStr != null) {
      transactions = (json.decode(txsStr) as List).map((i) => ClientTransaction.fromJson(i)).toList();
    } else {
      transactions = [];
    }

    final buysStr = prefs.getString(uKey('purchases'));
    if (buysStr != null) {
      purchases = (json.decode(buysStr) as List).map((i) => Purchase.fromJson(i)).toList();
    } else {
      purchases = [];
    }
    
    // Notificar para mostrar datos locales mientras se busca en la nube
    notifyListeners();

    // Sincronizar desde la nube en segundo plano (sin await para no bloquear UI)
    _mergeFromFirestoreIfAvailable().then((_) => notifyListeners());

    // Obtener tasa oficial al iniciar para mostrar precios en Bs inmediatamente
    BcvService.fetchRate().then((_) => notifyListeners());
  }

  Future<void> saveData() async {
    if (currentUserId == null) return;
    final prefs = await SharedPreferences.getInstance();
    final String uid = currentUserId!;
    
    String uKey(String key) => '${uid}_$key';

    await prefs.setDouble(uKey('initialCapital'), initialCapital);
    await prefs.setString(uKey('products'), json.encode(products.map((p) => p.toJson()).toList()));
    await prefs.setString(uKey('transactions'), json.encode(transactions.map((t) => t.toJson()).toList()));
    await prefs.setString(uKey('purchases'), json.encode(purchases.map((e) => e.toJson()).toList()));
    await prefs.setString(uKey('notes'), json.encode(notes.map((n) => n.toJson()).toList()));

    if (!useFirebasePrimaryAuth) {
      try {
        final supabase = Supabase.instance.client;
        // Upsert masivo en lugar de uno por uno para mayor velocidad
        if (products.isNotEmpty) {
          await supabase.from('products').upsert(products.map((p) => p.toSupabase()).toList());
        }
        if (transactions.isNotEmpty) {
          await supabase.from('transactions').upsert(transactions.map((t) => t.toSupabase()).toList());
          // Los pagos se sincronizan bajo demanda o podrías implementar batch aquí también
        }
        debugPrint('Sincronización con Supabase completada en batch.');
      } catch (e) {
        debugPrint('Error en sync Supabase: $e');
      }
    }

    await _pushToFirestore();
  }

  Future<void> _pushToFirestore() async {
    if (!firebaseOptionsConfigured) return;
    await ensureFirebaseInitialized();
    if (Firebase.apps.isEmpty) return;
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) return;
    try {
      await FirebaseFirestore.instance
          .collection('users')
          .doc(uid)
          .collection('stratos')
          .doc('app_state')
          .set({
        'initialCapital': initialCapital,
        'products': products.map((p) => p.toJson()).toList(),
        'transactions': transactions.map((t) => t.toJson()).toList(),
        'purchases': purchases.map((p) => p.toJson()).toList(),
        'notes': notes.map((n) => n.toJson()).toList(),
        'updatedAt': FieldValue.serverTimestamp(),
      });
      debugPrint('Firestore: datos guardados.');
    } catch (e) {
      debugPrint('Error sync Firestore: $e');
    }
  }

  Future<void> _mergeFromFirestoreIfAvailable() async {
    if (!firebaseOptionsConfigured) return;
    await ensureFirebaseInitialized();
    if (Firebase.apps.isEmpty) return;
    final fbUser = FirebaseAuth.instance.currentUser;
    if (fbUser == null) return;
    if (useFirebasePrimaryAuth) {
      if (fbUser.uid != currentUserId) return;
    } else {
      final sbUser = Supabase.instance.client.auth.currentUser;
      if (sbUser == null || fbUser.email?.toLowerCase() != sbUser.email?.toLowerCase()) return;
    }
    try {
      final snap = await FirebaseFirestore.instance
          .collection('users')
          .doc(fbUser.uid)
          .collection('stratos')
          .doc('app_state')
          .get();
      if (!snap.exists) return;
      final raw = snap.data();
      if (raw == null) return;
      final d = Map<String, dynamic>.from(raw);
      bool cloudHasData = false;
      if (d['products'] is List && (d['products'] as List).isNotEmpty) cloudHasData = true;
      if (d['transactions'] is List && (d['transactions'] as List).isNotEmpty) cloudHasData = true;
      if (d['purchases'] is List && (d['purchases'] as List).isNotEmpty) cloudHasData = true;
      if (d['notes'] is List && (d['notes'] as List).isNotEmpty) cloudHasData = true;
      if (d['initialCapital'] is num && (d['initialCapital'] as num) != 0) cloudHasData = true;
      if (!cloudHasData) return;

      if (d['initialCapital'] is num) initialCapital = (d['initialCapital'] as num).toDouble();
      if (d['products'] is List) {
        products = (d['products'] as List)
            .map((e) => Product.fromJson(Map<String, dynamic>.from(e as Map)))
            .toList();
      }
      if (d['transactions'] is List) {
        transactions = (d['transactions'] as List)
            .map((e) => ClientTransaction.fromJson(Map<String, dynamic>.from(e as Map)))
            .toList();
      }
      if (d['purchases'] is List) {
        purchases = (d['purchases'] as List)
            .map((e) => Purchase.fromJson(Map<String, dynamic>.from(e as Map)))
            .toList();
      }
      if (d['notes'] is List) {
        notes = (d['notes'] as List)
            .map((e) => Note.fromJson(Map<String, dynamic>.from(e as Map)))
            .toList();
      }
      final prefs = await SharedPreferences.getInstance();
      final String uid = currentUserId!;
      String uKey(String key) => '${uid}_$key';
      await prefs.setDouble(uKey('initialCapital'), initialCapital);
      await prefs.setString(uKey('products'), json.encode(products.map((p) => p.toJson()).toList()));
      await prefs.setString(uKey('transactions'), json.encode(transactions.map((t) => t.toJson()).toList()));
      await prefs.setString(uKey('purchases'), json.encode(purchases.map((e) => e.toJson()).toList()));
      await prefs.setString(uKey('notes'), json.encode(notes.map((n) => n.toJson()).toList()));
      debugPrint('Firestore: datos cargados desde la nube.');
    } catch (e) {
      debugPrint('Firestore merge: $e');
    }
  }

  void addPayment(String transactionId, double amount) {
    final t = transactions.firstWhere((tx) => tx.id == transactionId);
    if (t.balance > 0) {
      double act = amount > t.balance ? t.balance : amount;
      t.payments.add(PaymentRecord(act, DateTime.now()));


      saveData();
      notifyListeners();
    }
  }

  void updatePayment(String transactionId, int paymentIndex, double newAmount, DateTime newDate) {
    final t = transactions.firstWhere((tx) => tx.id == transactionId);
    if (paymentIndex >= 0 && paymentIndex < t.payments.length) {
      t.payments[paymentIndex].amount = newAmount;
      t.payments[paymentIndex].date = newDate;
      saveData();
      notifyListeners();
    }
  }

  void deletePayment(String transactionId, int paymentIndex) {
    try {
      final t = transactions.firstWhere((tx) => tx.id == transactionId);
      if (paymentIndex >= 0 && paymentIndex < t.payments.length) {
        t.payments.removeAt(paymentIndex);
        saveData();
        notifyListeners();
      }
    } catch (e) {
      print('Error al eliminar abono: $e');
    }
  }

  void deleteTransaction(String id) {
    transactions.removeWhere((tx) => tx.id == id);
    saveData();
    notifyListeners();
  }

  void archiveTransaction(String id) {
    final idx = transactions.indexWhere((tx) => tx.id == id);
    if (idx != -1) {
      transactions[idx].isArchived = true;
      saveData();
      notifyListeners();
    }
  }

  void unarchiveTransaction(String id) {
    final idx = transactions.indexWhere((tx) => tx.id == id);
    if (idx != -1) {
      transactions[idx].isArchived = false;
      saveData();
      notifyListeners();
    }
  }

  void updateDueDate(String id, DateTime date) {
    final idx = transactions.indexWhere((tx) => tx.id == id);
    if (idx != -1) {
      transactions[idx].dueDate = date;
      saveData();
      notifyListeners();
    }
  }

  void addTransaction(String client, String? phone, Product product, double quantity, double initialPayment, DateTime date, {DateTime? dueDate}) {
    transactions.add(
      ClientTransaction(
        id: DateTime.now().millisecondsSinceEpoch.toString(),
        clientName: client,
        phoneNumber: phone,
        product: product,
        quantity: quantity,
        pricePerUnit: product.price,
        payments: initialPayment > 0 ? [PaymentRecord(initialPayment, date)] : [],
        date: date,
        dueDate: dueDate,
      )
    );
    
    // Sincronización de Salida: Descontar del inventario (cantidad de unidades * porción definida)
    final pIdx = products.indexWhere((p) => p.id == product.id);
    if (pIdx != -1) {
      products[pIdx].stock -= (quantity * products[pIdx].saleQuantity);
    }
      

    saveData();
    notifyListeners();
  }

  void updateTransactionDates(List<String> ids, DateTime newDate) {
    bool updated = false;
    for (var i = 0; i < transactions.length; i++) {
      if (ids.contains(transactions[i].id)) {
        transactions[i] = ClientTransaction(
          id: transactions[i].id,
          clientName: transactions[i].clientName,
          phoneNumber: transactions[i].phoneNumber,
          product: transactions[i].product,
          quantity: transactions[i].quantity,
          pricePerUnit: transactions[i].pricePerUnit,
          payments: transactions[i].payments,
          date: newDate,
          dueDate: transactions[i].dueDate,
          isArchived: transactions[i].isArchived,
        );
        updated = true;
      }
    }
    if (updated) {
      saveData();
      notifyListeners();
    }
  }

  void addProduct(String name, double price, String priceCurrency, double cost, String costCurrency, String unit, String category, String? imagePath, double minStock) {
    products.add(Product(
      id: DateTime.now().millisecondsSinceEpoch.toString(),
      name: name,
      price: price,
      priceCurrency: priceCurrency,
      cost: cost,
      costCurrency: costCurrency,
      unit: unit,
      category: category,
      icon: Icons.inventory_2_outlined,
      imagePath: imagePath,
      minStock: minStock,
    ));
    saveData();
    notifyListeners();
  }

  void updateProduct(String id, String name, double price, String priceCurrency, double cost, String costCurrency, String unit, String category, String? imagePath, double minStock) {
    final idx = products.indexWhere((p) => p.id == id);
    if (idx != -1) {
      products[idx].name = name;
      products[idx].price = price;
      products[idx].priceCurrency = priceCurrency;
      products[idx].cost = cost;
      products[idx].costCurrency = costCurrency;
      products[idx].unit = unit;
      products[idx].category = category;
      products[idx].minStock = minStock;
      if (imagePath != null) products[idx].imagePath = imagePath;
      saveData();
      notifyListeners();
    }
  }

  void unarchiveProduct(String id) {
    final idx = products.indexWhere((p) => p.id == id);
    if (idx != -1) {
      products[idx].isArchived = false;
      saveData();
      notifyListeners();
    }
  }

  void deleteProduct(String id, {bool force = false}) {
    final idx = products.indexWhere((p) => p.id == id);
    if (idx != -1) {
      if (products[idx].stock > 0 && !force && !products[idx].isArchived) {
        // Protección: Si tiene stock y no está archivado, primero se oculta (archiva)
        products[idx].isArchived = true;
      } else {
        // Eliminación definitiva si: no tiene stock, ya estaba archivado, o se fuerza la acción.
        products.removeAt(idx);
      }
      saveData();
      notifyListeners();
    }
  }

  void updateInitialCapital(double amount) {
    initialCapital = amount;
    saveData();
    notifyListeners();
  }

  void addNote(String title, String content, Color color) {
    notes.insert(0, Note(
      id: DateTime.now().millisecondsSinceEpoch.toString(),
      title: title,
      content: content,
      date: DateTime.now(),
      color: color,
    ));
    saveData();
    notifyListeners();
  }

  void updateNote(String id, String title, String content, Color color) {
    final idx = notes.indexWhere((n) => n.id == id);
    if (idx != -1) {
      notes[idx].title = title;
      notes[idx].content = content;
      notes[idx].color = color;
      saveData();
      notifyListeners();
    }
  }

  void deleteNote(String id) {
    notes.removeWhere((n) => n.id == id);
    saveData();
    notifyListeners();
  }

  void addPurchase(String name, double cost, String costCurrency, double qty, String unit, String? provider) {
    final String purchaseId = DateTime.now().millisecondsSinceEpoch.toString();
    
    // Buscar si el producto existe (por nombre insensible a mayúsculas)
    int idx = products.indexWhere((p) => p.name.toLowerCase() == name.toLowerCase());
    String? prodId;
    
    if (idx != -1) {
      // Existe: sumar stock y actualizar costo
      products[idx].stock += qty;
      products[idx].cost = cost; 
      products[idx].costCurrency = costCurrency;
      products[idx].unit = unit;
      products[idx].isArchived = false; // Reactivar si estaba oculto
      prodId = products[idx].id;
    } else {
      // No existe: Crear nuevo
      prodId = purchaseId;
      products.add(Product(
        id: prodId,
        name: name,
        price: 0, 
        priceCurrency: costCurrency,
        cost: cost,
        costCurrency: costCurrency,
        unit: unit,
        category: 'Inventario',
        icon: Icons.inventory_2_outlined,
        stock: qty,
      ));
    }
    
    purchases.add(Purchase(
      id: purchaseId,
      productId: prodId,
      productName: name,
      amount: cost * qty,
      costPerUnit: cost,
      costCurrency: costCurrency,
      quantity: qty,
      unit: unit,
      provider: provider,
      date: DateTime.now(),
    ));
    

    saveData();
    notifyListeners();
  }

  void deletePurchase(String id) {
    purchases.removeWhere((p) => p.id == id);
    saveData();
    notifyListeners();
  }

  void updatePeriod(String period) {
    selectedPeriod = period;
    notifyListeners();
  }

  Future<void> setAuthenticated(bool val, {String? userId}) async {
    isAuthenticated = val;
    currentUserId = userId;
    if (val && userId != null) {
      await _loadData();
    } else {
      try {
        if (firebaseOptionsConfigured) {
          if (!_googleSignInInitialized) {
            await gsign.GoogleSignIn.instance.initialize(
              serverClientId: '585007402653-au7n79i47g887qghric1c0l2li4i2nib.apps.googleusercontent.com',
            );
            _googleSignInInitialized = true;
          }
          await gsign.GoogleSignIn.instance.signOut();
        }
      } catch (_) {}
      try {
        if (Firebase.apps.isNotEmpty) {
          await FirebaseAuth.instance.signOut();
        }
      } catch (_) {}
      initialCapital = 0.0;
      products = [];
      transactions = [];
      notes = [];
      purchases = [];
    }
    notifyListeners();
  }

  List<ClientTransaction> get filteredTransactions {
    if (selectedPeriod == 'Todo') return transactions;
    final now = DateTime.now();
    return transactions.where((tx) {
      if (selectedPeriod == 'Hoy') {
        return tx.date.year == now.year && tx.date.month == now.month && tx.date.day == now.day;
      } else if (selectedPeriod == 'Semana') {
        final weekAgo = now.subtract(const Duration(days: 7));
        return tx.date.isAfter(weekAgo);
      } else if (selectedPeriod == 'Mes') {
        return tx.date.year == now.year && tx.date.month == now.month;
      }
      return true;
    }).toList();
  }

  List<Purchase> get filteredPurchases {
    if (selectedPeriod == 'Todo') return purchases;
    final now = DateTime.now();
    return purchases.where((p) {
      if (selectedPeriod == 'Hoy') {
        return p.date.year == now.year && p.date.month == now.month && p.date.day == now.day;
      } else if (selectedPeriod == 'Semana') {
        final weekAgo = now.subtract(const Duration(days: 7));
        return p.date.isAfter(weekAgo);
      } else if (selectedPeriod == 'Mes') {
        return p.date.year == now.year && p.date.month == now.month;
      }
      return true;
    }).toList();
  }

  void resetFinancialData() {
    transactions.clear();
    purchases.clear();
    saveData();
    notifyListeners();
  }

  // Cálculos Financieros: Ventas Cobradas - Compras Realizadas
  double get totalPaymentsReceived => filteredTransactions.fold(0.0, (sum, tx) => sum + tx.amountPaid);
  
  double get totalPurchasesAmount => filteredPurchases.fold(0.0, (sum, p) => sum + p.amount);

  double get netProfit => totalPaymentsReceived - totalPurchasesAmount;

  double get roi {
    if (totalPurchasesAmount == 0) return 0.0;
    return (netProfit / totalPurchasesAmount) * 100;
  }
}

final appState = AppState();
final formatCurrency = NumberFormat.currency(symbol: '\$', decimalDigits: 2);

Widget buildDialogTitle(BuildContext context, String title) {
  return Row(
    children: [
      IconButton(
        icon: const Icon(Icons.arrow_back, color: Colors.white),
        onPressed: () => Navigator.pop(context),
      ),
      Expanded(
        child: Text(
          title, 
          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
        ),
      ),
    ],
  );
}

void showProductForm(BuildContext context, Product? product) {
  final nameCtrl = TextEditingController(text: product?.name ?? '');
  final targetPriceCtrl = TextEditingController(text: product?.targetPrice.toString() ?? '');
  final batchQtyCtrl = TextEditingController(text: product?.batchQuantity.toString() ?? '');
  final priceCurrency = product?.priceCurrency ?? '\$';
  final costCtrl = TextEditingController(text: product?.cost.toString() ?? '');
  final costCurrency = product?.costCurrency ?? '\$';
  final saleQtyCtrl = TextEditingController(text: product?.saleQuantity.toString() ?? '1');
  final stockValue = product?.stock ?? 0.0;
  final minStockCtrl = TextEditingController(text: product?.minStock.toString() ?? '1.0');
  final unitCtrl = TextEditingController(text: product?.unit ?? 'U');
  String selectedCategory = product?.category ?? 'Otros';
  String? currentImagePath = product?.imagePath;

  showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    backgroundColor: const Color(0xFF1E1E1E),
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
    builder: (ctx) => StatefulBuilder(
      builder: (context, setState) {
        return Padding(
          padding: EdgeInsets.only(
            bottom: MediaQuery.of(context).viewInsets.bottom + MediaQuery.of(context).padding.bottom + 16,
            left: 20, right: 20, top: 20
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(product == null ? 'Nuevo Producto' : 'Editar Producto', style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
                    IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.pop(ctx)),
                  ],
                ),
                const SizedBox(height: 16),
                Center(
                  child: GestureDetector(
                    onTap: () async {
                      final picker = ImagePicker();
                      final picked = await picker.pickImage(source: ImageSource.gallery);
                      if (picked != null) {
                        setState(() => currentImagePath = picked.path);
                      }
                    },
                    child: Container(
                      height: 100, width: 100,
                      decoration: BoxDecoration(
                        color: const Color(0xFF2A2A2A),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: const Color(0xFF800020), width: 1),
                      ),
                      child: currentImagePath != null
                          ? ClipRRect(borderRadius: BorderRadius.circular(16), child: Image.file(File(currentImagePath!), fit: BoxFit.cover))
                          : const Icon(Icons.add_a_photo_outlined, color: Colors.grey),
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                TextField(
                  controller: nameCtrl,
                  decoration: const InputDecoration(labelText: 'Nombre del Producto', prefixIcon: Icon(Icons.shopping_bag_outlined)),
                  textCapitalization: TextCapitalization.sentences,
                ),
                const SizedBox(height: 20),
                // --- SECCIÓN DE PRECIO POR LOTE ---
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.white.withOpacity(0.05),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: Colors.white10),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('CONFIGURACIÓN DE PRECIO (POR LOTE)', style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Colors.grey, letterSpacing: 1)),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: targetPriceCtrl,
                              onChanged: (_) => setState(() {}),
                              decoration: const InputDecoration(
                                labelText: 'Precio Total Lote', 
                                prefixText: '\$ ',
                                isDense: true,
                              ),
                              keyboardType: const TextInputType.numberWithOptions(decimal: true),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: TextField(
                              controller: batchQtyCtrl,
                              onChanged: (_) => setState(() {}),
                              decoration: InputDecoration(
                                labelText: 'Cant. Total Lote', 
                                suffixText: unitCtrl.text,
                                isDense: true,
                              ),
                              keyboardType: const TextInputType.numberWithOptions(decimal: true),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: saleQtyCtrl,
                              onChanged: (_) => setState(() {}),
                              decoration: InputDecoration(
                                labelText: 'Porción a vender', 
                                suffixText: unitCtrl.text,
                                isDense: true,
                              ),
                              keyboardType: const TextInputType.numberWithOptions(decimal: true),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text('Precio', style: TextStyle(fontSize: 11, color: Colors.grey)),
                                Builder(builder: (context) {
                                  final tp = double.tryParse(targetPriceCtrl.text) ?? 0.0;
                                  final bq = double.tryParse(batchQtyCtrl.text) ?? 1.0;
                                  final sq = double.tryParse(saleQtyCtrl.text) ?? 1.0;
                                  final suggestion = (tp / (bq > 0 ? bq : 1)) * sq;
                                  return Text(
                                    formatCurrency.format(suggestion),
                                    style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.greenAccent),
                                  );
                                }),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 20),
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: Colors.white.withOpacity(0.04),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: Colors.white10),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text('Stock Actual', style: TextStyle(fontSize: 11, color: Colors.grey)),
                            const SizedBox(height: 6),
                            Text('$stockValue ${unitCtrl.text}', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                          ],
                        ),
                      ),
                      Container(width: 1, height: 36, color: Colors.white12),
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.only(left: 16),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text('Costo Adq. (Unit)', style: TextStyle(fontSize: 11, color: Colors.grey)),
                              const SizedBox(height: 6),
                              Text('${costCurrency}${double.tryParse(costCtrl.text) ?? 0.0}', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Colors.orangeAccent)),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 20),
                TextField(
                  controller: minStockCtrl,
                  decoration: const InputDecoration(labelText: 'Mínimo de Stock para Notificar', prefixIcon: Icon(Icons.notifications_active_outlined)),
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                ),
                const SizedBox(height: 28),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF007BFF),
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                  onPressed: () {
                    final tp = double.tryParse(targetPriceCtrl.text) ?? 0.0;
                    final bq = double.tryParse(batchQtyCtrl.text) ?? 1.0;
                    final sq = double.tryParse(saleQtyCtrl.text) ?? 1.0;
                    
                    // Precio por porción de venta
                    final salePrice = (tp / (bq > 0 ? bq : 1)) * sq;
                    
                    final cost = double.tryParse(costCtrl.text) ?? 0.0;
                    final minStock = double.tryParse(minStockCtrl.text) ?? 1.0;

                    if (nameCtrl.text.isNotEmpty && tp > 0) {
                      if (product == null) {
                        appState.addProduct(nameCtrl.text, salePrice, priceCurrency, cost, costCurrency, unitCtrl.text, selectedCategory, currentImagePath, minStock);
                        final newProd = appState.products.last;
                        newProd.saleQuantity = sq;
                        newProd.targetPrice = tp;
                        newProd.batchQuantity = bq;
                        appState.saveData();
                      } else {
                        appState.updateProduct(product.id, nameCtrl.text, salePrice, priceCurrency, cost, costCurrency, unitCtrl.text, selectedCategory, currentImagePath, minStock);
                        final idx = appState.products.indexWhere((p) => p.id == product.id);
                        if (idx != -1) {
                          appState.products[idx].saleQuantity = sq;
                          appState.products[idx].targetPrice = tp;
                          appState.products[idx].batchQuantity = bq;
                          appState.saveData();
                          appState.notifyListeners();
                        }
                      }
                      Navigator.pop(ctx);
                    }
                  },
                  child: Text(product == null ? 'Agregar Producto' : 'Guardar Cambios', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                ),
                const SizedBox(height: 20),
              ],
            ),
          ),
        );
      }
    ),
  );
}

// --- MAIN APP ---

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = MyHttpOverrides();

  // Hacer que la barra de navegación de Android sea transparente/inmersiva
  SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
    systemNavigationBarColor: Color(0xFF121212),
    systemNavigationBarIconBrightness: Brightness.light,
    statusBarColor: Colors.transparent,
    statusBarIconBrightness: Brightness.light,
  ));
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);

  await ensureFirebaseInitialized();
  if (!firebaseOptionsConfigured) {
    debugPrint(
      'Firebase sin configurar: completa lib/firebase_options.dart y descarga android/app/google-services.json desde Firebase Console.',
    );
  } else {
    // Firebase se inicializa bajo demanda o en AppState
  }

  if (!firebaseOptionsConfigured) {
    await Supabase.initialize(
      url: 'https://tmkfajeeslmkjzdvsoea.supabase.co',
      anonKey: 'sb_publishable_zRnIWj0cz6eYmIjPZIFEQA_vDgNyKvJ',
    );
  } else {
    debugPrint('Supabase no se inicializa: usa Firebase (email o Google).');
  }

  runApp(const NusetosApp());
}

class NusetosApp extends StatelessWidget {
  const NusetosApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'NUSETOS',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: const Color(0xFF000000),
        primaryColor: const Color(0xFF007BFF),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFF007BFF),
          secondary: Color(0xFF007BFF),
          surface: Color(0xFF121212),
          onSurface: Color(0xFFE0E0E0),
        ),
        textTheme: const TextTheme(
          bodyLarge: TextStyle(color: Color(0xFFE0E0E0)),
          bodyMedium: TextStyle(color: Color(0xFFE0E0E0)),
        ),
        cardTheme: CardThemeData(
          color: const Color(0xFF121212),
          elevation: 4,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        ),
        appBarTheme: const AppBarTheme(
          backgroundColor: Color(0xFF000000),
          elevation: 0,
          centerTitle: true,
          titleTextStyle: TextStyle(color: Colors.white, fontSize: 22, fontWeight: FontWeight.bold, letterSpacing: 1.2),
        ),
        bottomNavigationBarTheme: const BottomNavigationBarThemeData(
          backgroundColor: Color(0xFF121212),
          selectedItemColor: Color(0xFF007BFF),
          unselectedItemColor: Colors.grey,
        ),
        floatingActionButtonTheme: const FloatingActionButtonThemeData(
          backgroundColor: Color(0xFF007BFF),
          foregroundColor: Colors.white,
        ),
        elevatedButtonTheme: ElevatedButtonThemeData(
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFF007BFF),
            foregroundColor: Colors.white,
          ),
        ),
        textButtonTheme: TextButtonThemeData(
          style: TextButton.styleFrom(
            foregroundColor: const Color(0xFF007BFF),
          ),
        ),
        outlinedButtonTheme: OutlinedButtonThemeData(
          style: OutlinedButton.styleFrom(
            foregroundColor: Colors.white,
            side: const BorderSide(color: Color(0xFF007BFF)),
          ),
        ),
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: const Color(0xFF1A1A1A),
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
          focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: Color(0xFF007BFF))),
          labelStyle: const TextStyle(color: Colors.grey),
        ),
      ),
      home: ListenableBuilder(
        listenable: appState,
        builder: (context, _) => appState.isAuthenticated 
          ? const HomePage() 
          : const LoginScreen(),
      ),
    );
  }
}

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _emailCtrl = TextEditingController();
  final _passCtrl = TextEditingController();
  final _nameCtrl = TextEditingController();
  bool _obscureText = true;
  bool _isLoading = false;
  bool _isRegisterMode = false;

  Future<void> _signInWithGoogle() async {
    setState(() => _isLoading = true);
    try {
      await ensureFirebaseInitialized();
      if (Firebase.apps.isEmpty) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Firebase no iniciado.')));
        return;
      }

      const sid = '585007402653-au7n79i47g887qghric1c0l2li4i2nib.apps.googleusercontent.com';
      
      if (!_googleSignInInitialized) {
        await gsign.GoogleSignIn.instance.initialize(
          serverClientId: sid,
          clientId: sid, // Se pasa a ambos por precaución en Android
        );
        _googleSignInInitialized = true;
      }

      final gsign.GoogleSignInAccount account = await gsign.GoogleSignIn.instance.authenticate(
        scopeHint: ['email', 'profile'],
      );

      final gsign.GoogleSignInAuthentication auth = account.authentication;
      final String? idToken = auth.idToken;

      if (idToken == null) {
        throw Exception('No se pudo obtener el ID de token de Google.');
      }

      final AuthCredential credential = GoogleAuthProvider.credential(
        idToken: idToken,
      );

      final UserCredential userCred = await FirebaseAuth.instance.signInWithCredential(credential);
      final User? u = userCred.user;
      if (u == null) return;

      final ref = FirebaseFirestore.instance.collection('users').doc(u.uid);
      final snap = await ref.get();
      
      if (!snap.exists) {
        await ref.set({
          'email': u.email,
          'full_name': u.displayName ?? 'Usuario Google',
          'is_active': true,
          'createdAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
      } else {
        // Verificar si está activo si ya existe
        final data = snap.data();
        final isActive = data?['is_active'] as bool? ?? true;
        if (!isActive) {
          await FirebaseAuth.instance.signOut();
          await gsign.GoogleSignIn.instance.signOut();
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('Cuenta suspendida.'), backgroundColor: Colors.red),
            );
          }
          return;
        }
      }

      await appState.setAuthenticated(true, userId: u.uid);
    } catch (e) {
      debugPrint('Google Sign-In Error: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Error: $e')));
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _loginWithFirebase(String email, String password) async {
    await ensureFirebaseInitialized();
    if (Firebase.apps.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('No se pudo iniciar Firebase. Revisa google-services.json y vuelve a instalar la app.')),
        );
      }
      return;
    }
    final cred = await FirebaseAuth.instance.signInWithEmailAndPassword(
      email: email,
      password: password,
    );
    final u = cred.user;
    if (u == null) return;

    final ref = FirebaseFirestore.instance.collection('users').doc(u.uid);
    var snap = await ref.get();
    if (!snap.exists) {
      await ref.set({
        'email': u.email,
        'full_name': u.displayName ?? 'Usuario',
        'is_active': true,
        'createdAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
      snap = await ref.get();
    }
    final data = snap.data();
    final isActive = data?['is_active'] as bool? ?? true;
    if (!isActive) {
      await FirebaseAuth.instance.signOut();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Cuenta suspendida. Contacte al administrador.'),
            backgroundColor: Color(0xFFD50000),
          ),
        );
      }
      return;
    }

    debugPrint('Login Firebase OK: ${u.uid}');
    await appState.setAuthenticated(true, userId: u.uid);
  }

  Future<void> _login() async {
    final email = _emailCtrl.text.trim();
    final password = _passCtrl.text;
    if (email.isEmpty || password.isEmpty) return;
    
    setState(() => _isLoading = true);
    
    try {
      await ensureFirebaseInitialized();
      if (useFirebasePrimaryAuth) {
        try {
          await _loginWithFirebase(email, password);
        } on FirebaseAuthException catch (e) {
          if (mounted) {
            String msg = 'Correo o contraseña incorrectos';
            if (e.code != 'user-not-found' &&
                e.code != 'wrong-password' &&
                e.code != 'invalid-credential') {
              msg = e.message ?? e.code;
            }
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
          }
        }
        return;
      }

      final response = await Supabase.instance.client.auth.signInWithPassword(
        email: email, 
        password: password,
      );
      
      final user = response.user;
      if (user != null) {
        debugPrint('Login exitoso en Auth. ID: ${user.id}');
        
        // 1. Intentar obtener el perfil por ID
        var profile = await Supabase.instance.client
            .from('profiles')
            .select()
            .eq('id', user.id)
            .maybeSingle();
        
        // 2. AUTO-REPARACIÓN INTELIGENTE:
        if (profile == null) {
          debugPrint('REPARANDO: Perfil no encontrado por ID, buscando por email...');
          
          final fullName = user.userMetadata?['full_name'] ?? 'Usuario NUSETOS';

          try {
            // Verificar si el email ya existe con otro ID para "limpiar"
            // Esto evita el error de "duplicate key"
            await Supabase.instance.client
                .from('profiles')
                .delete()
                .eq('email', user.email!);

            debugPrint('Creando perfil nuevo...');
            await Supabase.instance.client.from('profiles').insert({
              'id': user.id,
              'email': user.email,
              'full_name': fullName,
              'is_active': true,
            });
            
            // Re-intentar la consulta final
            profile = await Supabase.instance.client
                .from('profiles')
                .select()
                .eq('id', user.id)
                .maybeSingle();
            
            debugPrint('Perfil reparado con éxito.');
          } catch (e) {
            debugPrint('Error crítico en auto-reparación: $e');
          }
        }

        // 3. Verificación final de seguridad
        if (profile == null) {
          await Supabase.instance.client.auth.signOut();
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('Error: No se pudo sincronizar el perfil. Reintente.')),
            );
          }
          return;
        }

        // 4. Verificar si está activo
        final isActive = profile!['is_active'] == true;
        
        if (!isActive) {
          await Supabase.instance.client.auth.signOut();
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('Cuenta suspendida. Contacte al administrador.'),
                backgroundColor: Color(0xFFD50000),
              ),
            );
          }
        } else {
          debugPrint('¡Acceso concedido!');
          await ensureFirebaseSessionForUser(email, password);
          await appState.setAuthenticated(true, userId: user.id);
        }
      }
    } on AuthException catch (e) {
      debugPrint('AUTH ERROR: ${e.message}');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(e.message)),
        );
      }
    } catch (e) {
      debugPrint('LOGIN ERROR: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error al iniciar sesión: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _registerWithFirebase(String email, String password, String name) async {
    await ensureFirebaseInitialized();
    if (Firebase.apps.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('No se pudo iniciar Firebase. Revisa google-services.json y reinstala la app.')),
        );
      }
      return;
    }
    final cred = await FirebaseAuth.instance.createUserWithEmailAndPassword(
      email: email,
      password: password,
    );
    final u = cred.user;
    if (u == null) return;

    try {
      await FirebaseFirestore.instance.collection('users').doc(u.uid).set({
        'email': email,
        'full_name': name,
        'is_active': true,
        'createdAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
    } catch (e) {
      debugPrint('Firestore al registrar: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Usuario creado, pero Firestore rechazó el perfil. En Firebase Console → Firestore → Reglas, pega el contenido de firestore.rules del proyecto y publica. ($e)',
            ),
            duration: const Duration(seconds: 8),
          ),
        );
      }
    }

    await FirebaseAuth.instance.signOut();

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('¡Cuenta creada! Inicia sesión con tu email y contraseña.'),
          backgroundColor: Color(0xFF00C853),
        ),
      );
      setState(() {
        _isRegisterMode = false;
        _nameCtrl.clear();
        _passCtrl.clear();
      });
    }
  }

  Future<void> _register() async {
    final email = _emailCtrl.text.trim();
    final password = _passCtrl.text;
    final name = _nameCtrl.text.trim();
    if (email.isEmpty || password.isEmpty || name.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Complete todos los campos')),
      );
      return;
    }
    if (password.length < 6) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('La contraseña debe tener al menos 6 caracteres')),
      );
      return;
    }
    
    setState(() => _isLoading = true);
    
    try {
      await ensureFirebaseInitialized();
      if (useFirebasePrimaryAuth) {
        try {
          await _registerWithFirebase(email, password, name);
        } on FirebaseAuthException catch (e) {
          if (mounted) {
            String msg = 'Error al registrar';
            if (e.code == 'email-already-in-use') {
              msg = 'Este correo ya está registrado';
            } else if (e.code == 'weak-password') {
              msg = 'La contraseña es demasiado débil';
            } else {
              msg = e.message ?? e.code;
            }
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
          }
        } catch (e) {
          debugPrint('REGISTER FIREBASE ERROR: $e');
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Error: $e')));
          }
        }
        return;
      }

      // Crear usuario con full_name en userMetadata
      final response = await Supabase.instance.client.auth.signUp(
        email: email,
        password: password,
        data: {'full_name': name},
      );
      
      final user = response.user;
      if (user != null) {
        debugPrint('Auth creado. Insertando en tabla profiles para ID: ${user.id}');
        
        // Insertar perfil y capturar posibles errores de base de datos
        try {
          await Supabase.instance.client.from('profiles').upsert({
            'id': user.id,
            'email': email,
            'full_name': name,
            'is_active': true,
          });
          
          debugPrint('Perfil insertado con éxito en la base de datos.');
        } catch (dbError) {
          debugPrint('DB ERROR AL REGISTRAR: $dbError');
          // Si falla la DB, informamos pero cerramos sesión para no dejar un estado inconsistente
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text('Usuario creado, pero hubo un error en la base de datos: $dbError'),
                backgroundColor: Colors.orange,
              ),
            );
          }
        }

        if (firebaseOptionsConfigured && Firebase.apps.isNotEmpty) {
          try {
            final fbCred = await FirebaseAuth.instance.createUserWithEmailAndPassword(email: email, password: password);
            if (fbCred.user != null) {
              await FirebaseFirestore.instance.collection('users').doc(fbCred.user!.uid).set({
                'email': email,
                'full_name': name,
                'is_active': true,
                'createdAt': FieldValue.serverTimestamp(),
              }, SetOptions(merge: true));
            }
          } on FirebaseAuthException catch (e) {
            if (e.code != 'email-already-in-use') {
              debugPrint('Firebase registro paralelo: ${e.code} ${e.message}');
            }
          } catch (e) {
            debugPrint('Firebase registro paralelo: $e');
          }
        }

        // Cerrar sesión para que el usuario inicie manualmente
        await Supabase.instance.client.auth.signOut();
        
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('¡Cuenta creada con éxito! Ahora inicia sesión'),
              backgroundColor: Color(0xFF00C853),
            ),
          );
          setState(() {
            _isRegisterMode = false;
            _nameCtrl.clear();
            _passCtrl.clear();
          });
        }
      }
    } on AuthException catch (e) {
      debugPrint('AUTH ERROR: ${e.message} | ${e.statusCode}');
      if (mounted) {
        String msg = 'Error al registrar';
        if (e.message.contains('already registered')) {
          msg = 'Este correo ya está registrado';
        } else if (e.message.contains('valid email')) {
          msg = 'Ingrese un correo válido';
        } else {
          msg = e.message;
        }
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(msg)),
        );
      }
    } catch (e, st) {
      debugPrint('REGISTER ERROR: $e');
      debugPrint('STACK: $st');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            colors: [Color(0xFF0F2027), Color(0xFF203A43), Color(0xFF2C5364)],
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
          ),
        ),
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const Text(
                  'NUSETOS',
                  style: TextStyle(
                    fontSize: 48,
                    fontWeight: FontWeight.bold,
                    letterSpacing: 4,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  _isRegisterMode ? 'CREAR CUENTA' : 'SISTEMA DE GESTIÓN',
                  style: const TextStyle(
                    fontSize: 14,
                    color: Colors.white70,
                    letterSpacing: 2,
                  ),
                ),
                const SizedBox(height: 32),
                if (!kIsWeb) ...[
                  // Botón de Google Rediseñado (Premium)
                  InkWell(
                    onTap: _isLoading ? null : _signInWithGoogle,
                    borderRadius: BorderRadius.circular(16),
                    child: Container(
                      width: double.infinity,
                      height: 54,
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(16),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withOpacity(0.1),
                            blurRadius: 10,
                            offset: const Offset(0, 4),
                          ),
                        ],
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Image.network(
                            'https://www.google.com/images/branding/googleg/1x/googleg_standard_color_128dp.png',
                            height: 24,
                            errorBuilder: (context, error, stackTrace) => const Icon(Icons.account_circle, color: Colors.blue),
                            loadingBuilder: (context, child, loadingProgress) {
                              if (loadingProgress == null) return child;
                              return const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2));
                            },
                          ),
                          const SizedBox(width: 12),
                          const Text(
                            'Continuar con Google',
                            style: TextStyle(
                              color: Color(0xFF1E1E1E),
                              fontSize: 16,
                              fontWeight: FontWeight.w600,
                              letterSpacing: 0.5,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  const Row(
                    children: [
                      Expanded(child: Divider(color: Colors.white24)),
                      Padding(
                        padding: EdgeInsets.symmetric(horizontal: 12),
                        child: Text('o con email', style: TextStyle(color: Colors.white38, fontSize: 12)),
                      ),
                      Expanded(child: Divider(color: Colors.white24)),
                    ],
                  ),
                  const SizedBox(height: 24),
                ],
                // Campo de Nombre (solo en modo registro)
                AnimatedSize(
                  duration: const Duration(milliseconds: 300),
                  curve: Curves.easeInOut,
                  child: _isRegisterMode
                    ? Column(
                        children: [
                          TextField(
                            controller: _nameCtrl,
                            style: const TextStyle(color: Colors.white),
                            decoration: InputDecoration(
                              labelText: 'Nombre completo',
                              prefixIcon: const Icon(Icons.person_outline, color: Colors.white70),
                              filled: true,
                              fillColor: Colors.black26,
                              border: OutlineInputBorder(borderRadius: BorderRadius.circular(16), borderSide: BorderSide.none),
                              labelStyle: const TextStyle(color: Colors.white54),
                            ),
                            textCapitalization: TextCapitalization.words,
                          ),
                          const SizedBox(height: 20),
                        ],
                      )
                    : const SizedBox.shrink(),
                ),
                TextField(
                  controller: _emailCtrl,
                  style: const TextStyle(color: Colors.white),
                  decoration: InputDecoration(
                    labelText: 'Email',
                    prefixIcon: const Icon(Icons.email_outlined, color: Colors.white70),
                    filled: true,
                    fillColor: Colors.black26,
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(16), borderSide: BorderSide.none),
                    labelStyle: const TextStyle(color: Colors.white54),
                  ),
                  keyboardType: TextInputType.emailAddress,
                ),
                const SizedBox(height: 20),
                TextField(
                  controller: _passCtrl,
                  style: const TextStyle(color: Colors.white),
                  obscureText: _obscureText,
                  decoration: InputDecoration(
                    labelText: 'Password',
                    prefixIcon: const Icon(Icons.lock_outline, color: Colors.white70),
                    suffixIcon: IconButton(
                      icon: Icon(_obscureText ? Icons.visibility_off : Icons.visibility, color: Colors.white70),
                      onPressed: () => setState(() => _obscureText = !_obscureText),
                    ),
                    filled: true,
                    fillColor: Colors.black26,
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(16), borderSide: BorderSide.none),
                    labelStyle: const TextStyle(color: Colors.white54),
                  ),
                ),
                const SizedBox(height: 32),
                SizedBox(
                  width: double.infinity,
                  height: 56,
                  child: ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF00E5FF),
                      foregroundColor: Colors.black,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                      ),
                      elevation: 8,
                      shadowColor: const Color(0xFF00E5FF).withValues(alpha: 0.5),
                    ),
                    onPressed: _isLoading ? null : (_isRegisterMode ? _register : _login),
                    child: _isLoading 
                        ? const CircularProgressIndicator(color: Colors.black)
                        : Text(
                            _isRegisterMode ? 'Registrarse' : 'Entrar',
                            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                          ),
                  ),
                ),
                const SizedBox(height: 24),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      _isRegisterMode ? '¿Ya tienes cuenta?' : '¿No tienes cuenta?',
                      style: const TextStyle(color: Colors.white54, fontSize: 14),
                    ),
                    TextButton(
                      onPressed: () {
                        setState(() {
                          _isRegisterMode = !_isRegisterMode;
                          _passCtrl.clear();
                          _nameCtrl.clear();
                        });
                      },
                      child: Text(
                        _isRegisterMode ? 'Iniciar Sesión' : 'Regístrate',
                        style: const TextStyle(
                          color: Color(0xFF00E5FF),
                          fontWeight: FontWeight.bold,
                          fontSize: 14,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  int _currentIndex = 0;

  final List<Widget> _pages = [
    const CatalogScreen(),
    const CreditsScreen(),
    const DashboardScreen(),
    const NotesScreen(),
  ];

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.logout, color: Colors.white70),
          tooltip: 'Cerrar sesión',
          onPressed: () async {
            if (!useFirebasePrimaryAuth) {
              try {
                await Supabase.instance.client.auth.signOut();
              } catch (_) {}
            }
            await appState.setAuthenticated(false);
          },
        ),
        title: const Text('NUSETOS'),
        actions: [
          AnimatedBuilder(
            animation: appState,
            builder: (context, child) {
              final lowStockProducts = appState.products.where((p) => p.stock <= p.minStock && p.category == 'Inventario').toList();
              
              Widget icon = IconButton(
                icon: const Icon(Icons.notifications_none_outlined),
                onPressed: () {
                  if (lowStockProducts.isEmpty) {
                    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Todo está en orden')));
                    return;
                  }
                  showModalBottomSheet(
                    context: context,
                    backgroundColor: const Color(0xFF1E1E1E),
                    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
                    builder: (ctx) => Padding(
                      padding: const EdgeInsets.all(20),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Row(
                            children: [
                              Icon(Icons.warning_amber_rounded, color: Colors.orange),
                              SizedBox(width: 12),
                              Text('Alerta de Inventario', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                            ],
                          ),
                          const SizedBox(height: 16),
                          ...lowStockProducts.map((p) => ListTile(
                                leading: Icon(p.icon, color: Colors.grey),
                                title: Text(p.name, style: const TextStyle(fontWeight: FontWeight.bold)),
                                subtitle: Text('Stock actual: ${p.stock} ${p.unit} (Mínimo: ${p.minStock})'),
                                trailing: TextButton(
                                  child: const Text('Actualizar'),
                                  onPressed: () {
                                    Navigator.pop(ctx);
                                    showProductForm(context, p);
                                  },
                                ),
                              )),
                        ],
                      ),
                    ),
                  );
                },
              );

              if (lowStockProducts.isNotEmpty) {
                return Padding(
                  padding: const EdgeInsets.only(right: 8.0, top: 4),
                  child: Badge(
                    label: Text('${lowStockProducts.length}'),
                    backgroundColor: Colors.red,
                    child: icon,
                  ),
                );
              }
              return Padding(padding: const EdgeInsets.only(right: 8.0), child: icon);
            },
          ),
        ],
      ),
      body: AnimatedSwitcher(
        duration: const Duration(milliseconds: 300),
        child: _pages[_currentIndex],
      ),
      bottomNavigationBar: BottomNavigationBar(
        currentIndex: _currentIndex,
        type: BottomNavigationBarType.fixed,
        onTap: (index) => setState(() => _currentIndex = index),
        items: const [
          BottomNavigationBarItem(icon: Icon(Icons.inventory_2_outlined), label: 'Catálogo'),
          BottomNavigationBarItem(icon: Icon(Icons.group_outlined), label: 'Clientes'),
          BottomNavigationBarItem(icon: Icon(Icons.donut_large_outlined), label: 'Finanzas'),
          BottomNavigationBarItem(icon: Icon(Icons.notes_outlined), label: 'Notas'),
        ],
      ),
    );
  }
}

// --- CATALOG SCREEN ---

class CatalogScreen extends StatefulWidget {
  const CatalogScreen({super.key});

  @override
  State<CatalogScreen> createState() => _CatalogScreenState();
}

class _CatalogScreenState extends State<CatalogScreen> {
  final Map<String, double> _selectedProducts = {};
  bool _showArchived = false;
  String _searchQuery = '';

  void _confirmDeleteProduct(BuildContext context, Product product) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1E1E1E),
        title: buildDialogTitle(ctx, 'Eliminar Producto'),
        content: Text('¿Deseas eliminar "${product.name}" del catálogo?\n\nNota: Si aún tiene stock, se ocultará pero permanecerá en el inventario.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancelar', style: TextStyle(color: Colors.white70))),
          ElevatedButton(
            onPressed: () {
              appState.deleteProduct(product.id, force: product.isArchived);
              if (_selectedProducts.containsKey(product.id)) {
                setState(() => _selectedProducts.remove(product.id));
              }
              Navigator.pop(ctx);
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text(product.isArchived ? '${product.name} eliminado definitivamente' : '${product.name} ${product.stock > 0 ? "ocultado (con stock)" : "eliminado"}'))
              );
            },
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF800020)),
            child: Text(product.isArchived ? 'Eliminar Definitivamente' : 'Eliminar'),
          ),
        ],
      ),
    );
  }

  void _toggleProductSelection(Product product) {
    setState(() {
      if (_selectedProducts.containsKey(product.id)) {
        _selectedProducts.remove(product.id);
      } else {
        if (product.stock <= 0) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Este producto no tiene stock disponible')));
          return;
        }
        _selectedProducts[product.id] = 1.0;
      }
    });
  }


  Widget _buildCartSummary() {
    double total = 0;
    _selectedProducts.forEach((id, qty) {
      final p = appState.products.firstWhere((p) => p.id == id);
      total += p.price * qty;
    });

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: const BoxDecoration(
        color: Color(0xFF800020),
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      child: SafeArea(
        top: false,
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    GestureDetector(
                      onTap: () => setState(() => _selectedProducts.clear()),
                      child: const Icon(Icons.arrow_back, color: Colors.white, size: 20),
                    ),
                    const SizedBox(width: 8),
                    Text('${_selectedProducts.length} productos seleccionados', style: const TextStyle(fontWeight: FontWeight.bold, color: Colors.white, fontSize: 13)),
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.only(left: 28),
                  child: Text('Total: ${formatCurrency.format(total)}', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Colors.white)),
                ),
              ],
            ),
            ElevatedButton(
              onPressed: () => _showBatchSaleDialog(total),
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.white,
                foregroundColor: const Color(0xFF800020),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
              ),
              child: const Text('Confirmar Venta', style: TextStyle(fontWeight: FontWeight.bold)),
            ),
          ],
        ),
      ),
    );
  }

  void _showBatchSaleDialog(double initialTotal) {
    final clientCtrl = TextEditingController();
    final phoneCtrl = TextEditingController();
    final paymentCtrl = TextEditingController();
    
    // Controladores para las cantidades de cada producto
    final Map<String, TextEditingController> qtyControllers = {};
    _selectedProducts.forEach((id, qty) {
      qtyControllers[id] = TextEditingController(text: qty.toInt().toString());
    });

    DateTime selectedDate = DateTime.now();
    DateTime? dueDate;

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setStateModal) {
          // Calcular total dinámico
          double currentTotal = 0;
          _selectedProducts.forEach((id, _) {
            final p = appState.products.firstWhere((prod) => prod.id == id);
            final q = double.tryParse(qtyControllers[id]!.text) ?? 0;
            currentTotal += p.price * q;
          });

          return AlertDialog(
            backgroundColor: const Color(0xFF1E1E1E),
            titlePadding: const EdgeInsets.only(top: 8, left: 8, bottom: 0),
            title: buildDialogTitle(ctx, 'Procesar Venta'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    controller: clientCtrl,
                    decoration: const InputDecoration(labelText: 'Nombre del Cliente'),
                    textCapitalization: TextCapitalization.words,
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: phoneCtrl,
                    decoration: const InputDecoration(labelText: 'Teléfono (Opcional)'),
                    keyboardType: TextInputType.phone,
                  ),
                  const SizedBox(height: 16),
                  
                  const Divider(color: Colors.white10),
                  const Text('PRODUCTOS SELECCIONADOS', style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Colors.grey, letterSpacing: 1)),
                  const SizedBox(height: 12),
                  
                  // Lista de productos con inputs de cantidad
                  ..._selectedProducts.keys.map((id) {
                    final p = appState.products.firstWhere((prod) => prod.id == id);
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Row(
                        children: [
                          Expanded(
                            flex: 2,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(p.name, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold)),
                                Text('${formatCurrency.format(p.price)} c/u', style: const TextStyle(fontSize: 10, color: Colors.grey)),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          SizedBox(
                            width: 80,
                            child: TextField(
                              controller: qtyControllers[id],
                              keyboardType: const TextInputType.numberWithOptions(decimal: true),
                              textAlign: TextAlign.center,
                              decoration: const InputDecoration(
                                labelText: 'Cant.', 
                                isDense: true,
                                border: OutlineInputBorder(),
                                contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                              ),
                              onChanged: (_) => setStateModal(() {}),
                            ),
                          ),
                        ],
                      ),
                    );
                  }).toList(),
                  
                  const Divider(color: Colors.white10),
                  const SizedBox(height: 8),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Fecha de la Venta', style: TextStyle(color: Colors.white70, fontSize: 13)),
                    subtitle: Text(DateFormat('dd/MM/yyyy').format(selectedDate), style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 15)),
                    trailing: const Icon(Icons.calendar_today, color: Colors.white70, size: 20),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8), side: const BorderSide(color: Colors.white24)),
                    onTap: () async {
                      final picked = await showDatePicker(
                        context: context,
                        initialDate: selectedDate,
                        firstDate: DateTime(2000),
                        lastDate: DateTime(2100),
                      );
                      if (picked != null) setStateModal(() => selectedDate = picked);
                    },
                  ),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Fecha Límite de Pago', style: TextStyle(color: Colors.white70, fontSize: 13)),
                    subtitle: Text(dueDate == null ? 'No establecida' : DateFormat('dd/MM/yyyy').format(dueDate!), style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 15)),
                    trailing: const Icon(Icons.event_note, color: Colors.orangeAccent, size: 20),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8), side: const BorderSide(color: Colors.white24)),
                    onTap: () async {
                      final picked = await showDatePicker(
                        context: context,
                        initialDate: dueDate ?? selectedDate.add(const Duration(days: 7)),
                        firstDate: DateTime.now(),
                        lastDate: DateTime(2100),
                      );
                      if (picked != null) setStateModal(() => dueDate = picked);
                    },
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: paymentCtrl,
                    decoration: const InputDecoration(labelText: 'Abono Inicial (Opcional)'),
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  ),
                  const SizedBox(height: 20),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: const Color(0xFF800020).withOpacity(0.1),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: const Color(0xFF800020).withOpacity(0.3)),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text('TOTAL A PAGAR:', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12, color: Colors.white70)),
                        Text(formatCurrency.format(currentTotal), style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 18, color: Colors.white)),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancelar', style: TextStyle(color: Colors.grey))),
              ElevatedButton(
                style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF800020), foregroundColor: Colors.white),
                onPressed: () {
                  final pay = double.tryParse(paymentCtrl.text) ?? 0;
                  if (clientCtrl.text.isNotEmpty) {
                    double remainingPay = pay;

                    // Procesar cada producto con su cantidad final
                    qtyControllers.forEach((id, ctrl) {
                      final qty = double.tryParse(ctrl.text) ?? 0;
                      if (qty > 0) {
                        final p = appState.products.firstWhere((prod) => prod.id == id);
                        double txTotal = p.price * qty;
                        double allocatedPay = remainingPay > txTotal ? txTotal : remainingPay;
                        remainingPay -= allocatedPay;

                        appState.addTransaction(
                          clientCtrl.text,
                          phoneCtrl.text.isNotEmpty ? phoneCtrl.text : null,
                          p,
                          qty,
                          allocatedPay,
                          selectedDate,
                          dueDate: dueDate,
                        );
                      }
                    });

                    setState(() => _selectedProducts.clear());
                    Navigator.pop(ctx);
                    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Venta procesada con éxito')));
                  } else {
                    ScaffoldMessenger.of(ctx).showSnackBar(const SnackBar(content: Text('Por favor, ingresa el nombre del cliente')));
                  }
                },
                child: const Text('Guardar'),
              ),
            ],
          );
        }
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: appState,
      builder: (context, child) {
        final products = appState.products.where((p) {
          if (_showArchived) return p.isArchived;
          if (p.isArchived) return false;
          if (_searchQuery.isNotEmpty) {
            return p.name.toLowerCase().contains(_searchQuery.toLowerCase());
          }
          return true;
        }).toList();

        return Scaffold(
          backgroundColor: Colors.transparent,
          floatingActionButton: FloatingActionButton(
            backgroundColor: const Color(0xFF2A2A2A),
            foregroundColor: Colors.white,
            onPressed: () => showProductForm(context, null),
            child: const Icon(Icons.add_rounded),
          ),
          bottomNavigationBar: _selectedProducts.isEmpty ? null : _buildCartSummary(),
          body: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: TextField(
                        onChanged: (val) => setState(() => _searchQuery = val),
                        decoration: InputDecoration(
                          hintText: _showArchived ? 'Buscar archivados...' : 'Buscar productos...',
                          prefixIcon: const Icon(Icons.search_outlined, size: 20),
                          contentPadding: const EdgeInsets.symmetric(vertical: 0, horizontal: 16),
                          filled: true,
                          fillColor: const Color(0xFF1E1E1E),
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      decoration: BoxDecoration(
                        color: _showArchived ? const Color(0xFF800020) : const Color(0xFF1E1E1E),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: IconButton(
                        icon: Icon(_showArchived ? Icons.archive : Icons.archive_outlined, color: _showArchived ? Colors.white : Colors.grey),
                        tooltip: _showArchived ? 'Ver Catálogo' : 'Ver Archivados',
                        onPressed: () => setState(() => _showArchived = !_showArchived),
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 8.0),
                  child: products.isEmpty 
                  ? Center(child: Text(_searchQuery.isEmpty ? 'No hay productos' : 'No se encontraron productos', style: const TextStyle(color: Colors.grey)))
                  : GridView.builder(
                    itemCount: products.length,
                    gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: 2,
                      childAspectRatio: 0.75,
                      crossAxisSpacing: 16,
                      mainAxisSpacing: 16,
                    ),
                    itemBuilder: (context, index) {
                final product = products[index];
                final isSelected = _selectedProducts.containsKey(product.id);
                final selectedQty = _selectedProducts[product.id];

                return Card(
                  color: isSelected ? const Color(0xFF800020).withOpacity(0.15) : const Color(0xFF1E1E1E),
                  shape: RoundedRectangleBorder(
                    side: isSelected ? const BorderSide(color: Color(0xFF800020), width: 2) : BorderSide.none,
                    borderRadius: BorderRadius.circular(16)
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () => _toggleProductSelection(product),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(
                          flex: 3,
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              product.imagePath != null
                                  ? Image.file(File(product.imagePath!), fit: BoxFit.cover)
                                  : Container(
                                      color: const Color(0xFF2A2A2A),
                                      child: Icon(product.icon, size: 40, color: Colors.grey),
                                    ),
                              if (isSelected)
                                Positioned.fill(
                                  child: Container(
                                    color: const Color(0xFF800020).withOpacity(0.3),
                                    child: Center(
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                                        decoration: BoxDecoration(color: Colors.black87, borderRadius: BorderRadius.circular(16)),
                                        child: Text('x$selectedQty', style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16, color: Colors.white)),
                                      ),
                                    ),
                                  ),
                                ),
                              // Botón EDITAR (Esquina Superior Izquierda)
                                Positioned(
                                  top: 5,
                                  left: 5,
                                  child: Container(
                                    decoration: BoxDecoration(
                                      color: Colors.black54,
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                    child: IconButton(
                                      icon: const Icon(Icons.edit_outlined, size: 18, color: Colors.white),
                                      onPressed: () => showProductForm(context, product),
                                      padding: const EdgeInsets.all(4),
                                      constraints: const BoxConstraints(minWidth: 18, minHeight: 18),
                                    ),
                                  ),
                                ),
                                // Botón ELIMINAR (Esquina Superior Derecha) - Visible para todos siguiendo reglas de AppState
                                Positioned(
                                  top: 5,
                                  right: 5,
                                  child: Row(
                                    children: [
                                      if (_showArchived)
                                        Container(
                                          margin: const EdgeInsets.only(right: 5),
                                          decoration: BoxDecoration(
                                            color: const Color(0xFF007BFF),
                                            borderRadius: BorderRadius.circular(8),
                                          ),
                                          child: IconButton(
                                            icon: const Icon(Icons.unarchive_outlined, size: 18, color: Colors.white),
                                            onPressed: () {
                                              appState.unarchiveProduct(product.id);
                                              ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('${product.name} devuelto al catálogo')));
                                            },
                                            padding: const EdgeInsets.all(4),
                                            constraints: const BoxConstraints(minWidth: 18, minHeight: 18),
                                          ),
                                        ),
                                      Container(
                                        decoration: BoxDecoration(
                                          color: Colors.black54,
                                          borderRadius: BorderRadius.circular(8),
                                        ),
                                        child: IconButton(
                                          icon: Icon(_showArchived ? Icons.delete_forever : Icons.close, size: 18, color: Colors.white70),
                                          onPressed: () => _confirmDeleteProduct(context, product),
                                          padding: const EdgeInsets.all(4),
                                          constraints: const BoxConstraints(minWidth: 18, minHeight: 18),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                            ],
                          ),
                        ),
                        Expanded(
                          flex: 2,
                          child: Padding(
                            padding: const EdgeInsets.all(10.0),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  product.name.toUpperCase(),
                                  style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  '(\$${product.price.toStringAsFixed(2)}/${(product.price * BcvService.currentRate).toStringAsFixed(2).replaceAll('.', ',')})',
                                  style: const TextStyle(color: Color(0xFF007BFF), fontSize: 13, fontWeight: FontWeight.w900),
                                ),
                                const Spacer(),
                                Row(
                                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                  children: [
                                    Text('Stock: ${product.stock} ${product.unit}', style: const TextStyle(fontSize: 10, color: Colors.grey)),
                                    if (product.stock <= 0)
                                      Builder(
                                        builder: (context) {
                                          bool hasPurchased = appState.purchases.any((p) => p.productName.toLowerCase() == product.name.toLowerCase());
                                          return Container(
                                            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                                            decoration: BoxDecoration(
                                              color: hasPurchased ? const Color(0xFF800020) : Colors.blueGrey, 
                                              borderRadius: BorderRadius.circular(4)
                                            ),
                                            child: Text(
                                              hasPurchased ? 'SIN STOCK' : 'PRÓXIMAMENTE', 
                                              style: const TextStyle(fontSize: 8, fontWeight: FontWeight.bold, color: Colors.white)
                                            ),
                                          );
                                        }
                                      ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ],
    ),
  );
      }
    );
  }
}

class CreditsScreen extends StatefulWidget {
  const CreditsScreen({super.key});

  @override
  State<CreditsScreen> createState() => _CreditsScreenState();
}

class _CreditsScreenState extends State<CreditsScreen> {
  String _searchQuery = '';

  String _normalizeName(String name) {
    return name.trim().toLowerCase()
        .replaceAll('á', 'a')
        .replaceAll('é', 'e')
        .replaceAll('í', 'i')
        .replaceAll('ó', 'o')
        .replaceAll('ú', 'u')
        .replaceAll(RegExp(r'\s+'), ' ');
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: appState,
      builder: (context, child) {
        // Obtenemos transacciones y agrupamos por nombre (case-insensitive)
        final allTransactions = appState.transactions;
        
        // Agrupar por nombre de cliente normalizado, ignorando archivados
        Map<String, List<ClientTransaction>> clientGroups = {};
        for (var tx in allTransactions) {
          if (!tx.isArchived) {
            String key = _normalizeName(tx.clientName);
            clientGroups.putIfAbsent(key, () => []).add(tx);
          }
        }

        // Filtrar por búsqueda
        final filteredKeys = clientGroups.keys.where((k) {
          final clientName = clientGroups[k]!.first.clientName;
          return clientName.toLowerCase().contains(_searchQuery.toLowerCase());
        }).toList();

        // Ordenar: Clientes con deuda arriba, luego alfabéticamente
        filteredKeys.sort((a, b) {
          double balanceA = clientGroups[a]!.fold(0, (sum, tx) => sum + tx.balance);
          double balanceB = clientGroups[b]!.fold(0, (sum, tx) => sum + tx.balance);
          if (balanceA > 0 && balanceB <= 0) return -1;
          if (balanceA <= 0 && balanceB > 0) return 1;
          return clientGroups[a]!.first.clientName.compareTo(clientGroups[b]!.first.clientName);
        });

        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      onChanged: (val) => setState(() => _searchQuery = val),
                      decoration: InputDecoration(
                        hintText: 'Buscar cliente...',
                        prefixIcon: const Icon(Icons.search_outlined, size: 20),
                        contentPadding: const EdgeInsets.symmetric(vertical: 0, horizontal: 16),
                        filled: true,
                        fillColor: const Color(0xFF1E1E1E),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton(
                    icon: const Icon(Icons.history, color: Colors.white),
                    tooltip: 'Historial de Clientes',
                    onPressed: () => _showArchivedClientsHistory(context),
                  ),
                ],
              ),
            ),
            Expanded(
              child: filteredKeys.isEmpty
                  ? Center(child: Text(_searchQuery.isEmpty ? 'No hay transacciones' : 'No se encontró el cliente', style: const TextStyle(color: Colors.grey)))
                  : ListView.builder(
                      padding: const EdgeInsets.all(12),
                      itemCount: filteredKeys.length,
                      itemBuilder: (context, index) {
                        final key = filteredKeys[index];
                        final txs = clientGroups[key]!;
                        final clientName = txs.first.clientName;
                        final phoneNumber = txs.first.phoneNumber;
                        final totalBalance = txs.fold(0.0, (sum, tx) => sum + tx.balance);
                        final isFullyPaid = totalBalance < 0.01;

                        return Card(
                          key: Key('client_card_$key'),
                          margin: const EdgeInsets.only(bottom: 16),
                          clipBehavior: Clip.antiAlias,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                          child: Theme(
                            data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
                            child: ExpansionTile(
                              tilePadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                              title: Row(
                                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                children: [
                                  Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(clientName.toUpperCase(), style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold, letterSpacing: 1)),
                                      if (phoneNumber != null) Text(phoneNumber, style: const TextStyle(fontSize: 12, color: Colors.grey)),
                                    ],
                                  ),
                                  Column(
                                    crossAxisAlignment: CrossAxisAlignment.end,
                                    children: [
                                      Text(
                                        formatCurrency.format(totalBalance),
                                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: isFullyPaid ? const Color(0xFF00C853) : const Color(0xFFD50000)),
                                      ),
                                      Container(
                                        margin: const EdgeInsets.only(top: 4),
                                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                        decoration: BoxDecoration(
                                          color: isFullyPaid ? const Color(0xFF00C853).withOpacity(0.1) : const Color(0xFFD50000).withOpacity(0.1),
                                          borderRadius: BorderRadius.circular(12),
                                          border: Border.all(color: isFullyPaid ? const Color(0xFF00C853) : const Color(0xFFD50000)),
                                        ),
                                        child: Text(
                                          isFullyPaid ? 'AL DÍA' : 'PENDIENTE',
                                          style: TextStyle(color: isFullyPaid ? const Color(0xFF00C853) : const Color(0xFFD50000), fontWeight: FontWeight.bold, fontSize: 10),
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                              children: [
                                Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      if (isFullyPaid) ...[
                                        Align(
                                          alignment: Alignment.centerRight,
                                          child: TextButton.icon(
                                            icon: const Icon(Icons.archive_outlined, color: Colors.grey, size: 20),
                                            label: const Text('Ocultar Cliente', style: TextStyle(color: Colors.grey)),
                                            onPressed: () => _confirmArchiveClient(context, txs, clientName),
                                          ),
                                        ),
                                      ],
                                      if (!isFullyPaid) ...[
                                        Container(
                                          width: double.infinity,
                                          padding: const EdgeInsets.all(12),
                                          margin: const EdgeInsets.only(bottom: 8),
                                          decoration: BoxDecoration(
                                            color: Colors.orangeAccent.withOpacity(0.1),
                                            borderRadius: BorderRadius.circular(12),
                                            border: Border.all(color: Colors.orangeAccent.withOpacity(0.3)),
                                          ),
                                          child: Row(
                                            children: [
                                              const Icon(Icons.event_note, color: Colors.orangeAccent, size: 20),
                                              const SizedBox(width: 12),
                                              Expanded(
                                                child: Column(
                                                  crossAxisAlignment: CrossAxisAlignment.start,
                                                  children: [
                                                    const Text('FECHA LÍMITE DE PAGO', style: TextStyle(fontSize: 10, color: Colors.orangeAccent, fontWeight: FontWeight.bold)),
                                                    Text(
                                                      txs.any((tx) => tx.dueDate != null) 
                                                        ? DateFormat('dd/MM/yyyy').format(txs.firstWhere((tx) => tx.dueDate != null).dueDate!)
                                                        : 'No establecida',
                                                      style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
                                                    ),
                                                  ],
                                                ),
                                              ),
                                              TextButton(
                                                onPressed: () async {
                                                  final currentDueDate = txs.any((tx) => tx.dueDate != null) ? txs.firstWhere((tx) => tx.dueDate != null).dueDate : null;
                                                  final picked = await showDatePicker(
                                                    context: context,
                                                    initialDate: currentDueDate ?? DateTime.now().add(const Duration(days: 7)),
                                                    firstDate: DateTime.now().subtract(const Duration(days: 365)),
                                                    lastDate: DateTime(2100),
                                                  );
                                                  if (picked != null) {
                                                    for (var tx in txs) {
                                                      appState.updateDueDate(tx.id, picked);
                                                    }
                                                    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Fecha límite actualizada')));
                                                  }
                                                },
                                                child: const Text('EDITAR'),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ],
                                      const Divider(color: Colors.white10),
                                      const Text('PRODUCTOS ADQUIRIDOS', style: TextStyle(fontSize: 11, color: Colors.grey, fontWeight: FontWeight.bold, letterSpacing: 1)),
                                      const SizedBox(height: 12),
                                      ...(() {
                                        Map<String, Map<String, dynamic>> grouped = {};
                                        for (var tx in txs) {
                                          final key = tx.product.name.toLowerCase();
                                          if (grouped.containsKey(key)) {
                                            grouped[key]!['qty'] += tx.quantity;
                                            grouped[key]!['total'] += tx.total;
                                            grouped[key]!['balance'] += tx.balance;
                                            if (tx.date.isAfter(grouped[key]!['date'])) {
                                              grouped[key]!['date'] = tx.date;
                                            }
                                            grouped[key]!['ids'].add(tx.id);
                                          } else {
                                            grouped[key] = {
                                              'name': tx.product.name,
                                              'qty': tx.quantity,
                                              'total': tx.total,
                                              'balance': tx.balance,
                                              'date': tx.date,
                                              'unit': tx.product.unit,
                                              'ids': [tx.id],
                                            };
                                          }
                                        }
                                        return grouped.values.map((g) => Dismissible(
                                              key: Key(g['name']),
                                              direction: DismissDirection.endToStart,
                                              background: Container(
                                                alignment: Alignment.centerRight,
                                                padding: const EdgeInsets.symmetric(horizontal: 20),
                                                decoration: BoxDecoration(color: const Color(0xFF800020), borderRadius: BorderRadius.circular(8)),
                                                child: const Icon(Icons.delete_outline, color: Colors.white),
                                              ),
                                              onDismissed: (_) {
                                                for (var id in g['ids']) {
                                                  appState.deleteTransaction(id);
                                                }
                                              },
                                              child: Padding(
                                                padding: const EdgeInsets.only(bottom: 12),
                                                child: Column(
                                                  crossAxisAlignment: CrossAxisAlignment.start,
                                                  children: [
                                                    Row(
                                                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                                      children: [
                                                        Expanded(
                                                          child: Column(
                                                            crossAxisAlignment: CrossAxisAlignment.start,
                                                            children: [
                                                              Text(
                                                                '${g['name'].toUpperCase()} (x${g['qty']} unidades)',
                                                                style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
                                                              ),
                                                              Row(
                                                                children: [
                                                                  Text(
                                                                    'Última: ${DateFormat('dd/MM/yyyy').format(g['date'])}',
                                                                    style: const TextStyle(fontSize: 10, color: Colors.grey),
                                                                  ),
                                                                  const SizedBox(width: 4),
                                                                  GestureDetector(
                                                                    onTap: () async {
                                                                      final pickedDate = await showDatePicker(
                                                                        context: context,
                                                                        initialDate: g['date'],
                                                                        firstDate: DateTime(2000),
                                                                        lastDate: DateTime(2100),
                                                                        builder: (context, child) {
                                                                          return Theme(
                                                                            data: Theme.of(context).copyWith(
                                                                              colorScheme: const ColorScheme.dark(
                                                                                primary: Color(0xFF800020),
                                                                                onPrimary: Colors.white,
                                                                                surface: Color(0xFF1E1E1E),
                                                                                onSurface: Colors.white,
                                                                              ),
                                                                            ),
                                                                            child: child!,
                                                                          );
                                                                        },
                                                                      );
                                                                      if (pickedDate != null) {
                                                                        appState.updateTransactionDates(List<String>.from(g['ids']), pickedDate);
                                                                        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Fecha actualizada')));
                                                                      }
                                                                    },
                                                                    child: const Icon(Icons.edit_calendar, size: 14, color: Colors.grey),
                                                                  ),
                                                                ],
                                                              ),
                                                            ],
                                                          ),
                                                        ),
                                                        Text(formatCurrency.format(g['total']), style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
                                                      ],
                                                    ),
                                                    if (g['balance'] > 0)
                                                      Padding(
                                                        padding: const EdgeInsets.only(top: 4),
                                                        child: Text(
                                                          'Pendiente: ${formatCurrency.format(g['balance'])}',
                                                          style: const TextStyle(fontSize: 11, color: Color(0xFF800020), fontWeight: FontWeight.bold),
                                                        ),
                                                      ),
                                                  ],
                                                ),
                                              ),
                                            ));
                                      })(),
                                      const Divider(height: 24, color: Colors.white10),
                                      const Text('HISTORIAL DE ABONOS', style: TextStyle(fontSize: 11, color: Colors.grey, fontWeight: FontWeight.bold, letterSpacing: 1)),
                                      const SizedBox(height: 8),
                                      ...(() {
                                        // Build a flat list of payments with their parent tx info
                                        List<Map<String, dynamic>> allPaymentEntries = [];
                                        for (var tx in txs) {
                                          for (int i = 0; i < tx.payments.length; i++) {
                                            allPaymentEntries.add({'tx': tx, 'index': i, 'payment': tx.payments[i]});
                                          }
                                        }
                                        if (allPaymentEntries.isEmpty) return [const Padding(padding: EdgeInsets.only(bottom: 16), child: Text('No hay abonos registrados.', style: TextStyle(color: Colors.grey, fontSize: 12)))];
                                        allPaymentEntries.sort((a, b) => (b['payment'] as PaymentRecord).date.compareTo((a['payment'] as PaymentRecord).date));
                                        return allPaymentEntries.map((entry) {
                                          final PaymentRecord p = entry['payment'];
                                          final ClientTransaction tx = entry['tx'];
                                          final int idx = entry['index'];
                                          return Padding(
                                            padding: const EdgeInsets.only(bottom: 6),
                                            child: Row(
                                              children: [
                                                Expanded(child: Text(DateFormat('dd/MM/yyyy • HH:mm').format(p.date), style: const TextStyle(fontSize: 12, color: Colors.white70))),
                                                Text('+ ${formatCurrency.format(p.amount)}', style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: Colors.green)),
                                                const SizedBox(width: 4),
                                                GestureDetector(
                                                  onTap: () => _showEditPaymentDialog(context, tx, idx, p),
                                                  child: const Icon(Icons.edit, size: 14, color: Colors.grey),
                                                ),
                                              ],
                                            ),
                                          );
                                        }).toList();
                                      })(),
                                      const SizedBox(height: 16),
                                      Row(
                                        children: [
                                          Expanded(
                                            child: ElevatedButton.icon(
                                              onPressed: isFullyPaid ? null : () => _showMultiAbonoDialog(context, txs, clientName),
                                              icon: const Icon(Icons.add_card_outlined, size: 18),
                                              label: const Text('Abonar Todo'),
                                              style: ElevatedButton.styleFrom(
                                                backgroundColor: const Color(0xFF800020),
                                                disabledBackgroundColor: Colors.white10,
                                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                                              ),
                                            ),
                                          ),
                                          const SizedBox(width: 8),
                                          IconButton(
                                            icon: const Icon(Icons.share_outlined, color: Colors.greenAccent),
                                            onPressed: () => _shareTotalOnWhatsApp(clientName, phoneNumber, txs, totalBalance),
                                          ),
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ],
        );
      },
    );
  }

  void _showMultiAbonoDialog(BuildContext context, List<ClientTransaction> txs, String name) {
    final payCtrl = TextEditingController();
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1E1E1E),
        title: Text('Abono: $name'),
        content: TextField(
          controller: payCtrl,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'Monto a abonar (USD)'),
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancelar')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF800020), foregroundColor: Colors.white),
            onPressed: () {
              double amount = double.tryParse(payCtrl.text) ?? 0;
              if (amount > 0) {
                // Aplicar el abono a las deudas cronológicamente (más viejas primero)
                double remaining = amount;
                List<ClientTransaction> sortedTxs = List.from(txs)..sort((a, b) => a.date.compareTo(b.date));
                for (var tx in sortedTxs) {
                  if (remaining <= 0.001) break;
                  if (tx.balance > 0.001) {
                    double toPay = remaining > tx.balance ? tx.balance : remaining;
                    appState.addPayment(tx.id, toPay);
                    remaining -= toPay;
                  }
                }
                Navigator.pop(ctx);
              }
            },
            child: const Text('Confirmar'),
          ),
        ],
      ),
    );
  }

  void _showEditPaymentDialog(BuildContext context, ClientTransaction tx, int paymentIndex, PaymentRecord payment) {
    final amountCtrl = TextEditingController(text: payment.amount.toString());
    DateTime selectedDate = payment.date;

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setStateDialog) {
          return AlertDialog(
            backgroundColor: const Color(0xFF1E1E1E),
            title: const Text('Editar Abono'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: amountCtrl,
                  decoration: const InputDecoration(labelText: 'Monto', prefixText: '\$ '),
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                ),
                const SizedBox(height: 12),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text('Fecha: ${DateFormat('dd/MM/yyyy • HH:mm').format(selectedDate)}', style: const TextStyle(fontSize: 14)),
                  trailing: const Icon(Icons.edit_calendar, color: Colors.grey),
                  onTap: () async {
                    final picked = await showDatePicker(
                      context: context,
                      initialDate: selectedDate,
                      firstDate: DateTime(2000),
                      lastDate: DateTime(2100),
                      builder: (context, child) {
                        return Theme(
                          data: Theme.of(context).copyWith(
                            colorScheme: const ColorScheme.dark(
                              primary: Color(0xFF800020),
                              onPrimary: Colors.white,
                              surface: Color(0xFF1E1E1E),
                              onSurface: Colors.white,
                            ),
                          ),
                          child: child!,
                        );
                      },
                    );
                    if (picked != null) {
                      setStateDialog(() {
                        selectedDate = DateTime(picked.year, picked.month, picked.day, selectedDate.hour, selectedDate.minute);
                      });
                    }
                  },
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () {
                  showDialog(
                    context: ctx,
                    builder: (ctx2) => AlertDialog(
                      backgroundColor: const Color(0xFF1E1E1E),
                      title: const Text('Eliminar Abono'),
                      content: const Text('¿Estás seguro de que deseas eliminar este abono?'),
                      actions: [
                        TextButton(onPressed: () => Navigator.pop(ctx2), child: const Text('Cancelar')),
                        ElevatedButton(
                          style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF800020)),
                          onPressed: () {
                            appState.deletePayment(tx.id, paymentIndex);
                            Navigator.pop(ctx2); // Cerrar confirmación
                            Navigator.pop(ctx);  // Cerrar edición
                            ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Abono eliminado')));
                          },
                          child: const Text('Eliminar'),
                        ),
                      ],
                    ),
                  );
                },
                child: const Text('Eliminar', style: TextStyle(color: Colors.redAccent)),
              ),
              const Spacer(),
              TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancelar')),
              ElevatedButton(
                style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF800020), foregroundColor: Colors.white),
                onPressed: () {
                  final val = double.tryParse(amountCtrl.text) ?? 0;
                  if (val > 0) {
                    appState.updatePayment(tx.id, paymentIndex, val, selectedDate);
                    Navigator.pop(ctx);
                    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Abono actualizado')));
                  }
                },
                child: const Text('Guardar'),
              ),
            ],
          );
        }
      ),
    );
  }

  void _confirmArchiveClient(BuildContext context, List<ClientTransaction> txs, String name) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1E1E1E),
        title: const Text('Ocultar Cliente'),
        content: Text('¿Deseas ocultar a $name de la lista y enviarlo al historial?'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancelar')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF800020), foregroundColor: Colors.white),
            onPressed: () {
              for (var tx in txs) {
                appState.archiveTransaction(tx.id);
              }
              Navigator.pop(ctx);
              ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Cliente $name movido al historial.')));
            },
            child: const Text('Ocultar'),
          ),
        ],
      ),
    );
  }

  void _showArchivedClientsHistory(BuildContext context) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF1E1E1E),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (ctx) => StatefulBuilder(
        builder: (context, setStateModal) {
          final archivedTxs = appState.transactions.where((tx) => tx.isArchived).toList();
          Map<String, List<ClientTransaction>> archGroups = {};
          for (var tx in archivedTxs) {
            String key = _normalizeName(tx.clientName);
            archGroups.putIfAbsent(key, () => []).add(tx);
          }
          final keys = archGroups.keys.toList();
          keys.sort((a, b) => archGroups[a]!.first.clientName.compareTo(archGroups[b]!.first.clientName));

          return SizedBox(
            height: MediaQuery.of(context).size.height * 0.8,
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.all(16.0),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text('Historial de Clientes', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                      IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.pop(ctx)),
                    ],
                  ),
                ),
                Expanded(
                  child: keys.isEmpty
                    ? const Center(child: Text('El historial está vacío', style: TextStyle(color: Colors.grey)))
                    : ListView.builder(
                        itemCount: keys.length,
                        itemBuilder: (context, index) {
                          final txs = archGroups[keys[index]]!;
                          final name = txs.first.clientName;
                          return ListTile(
                            key: Key('archived_tile_${keys[index]}'),
                            title: Text(name.toUpperCase(), style: const TextStyle(fontWeight: FontWeight.bold)),
                            subtitle: Text('${txs.length} transacciones registradas'),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                IconButton(
                                  icon: const Icon(Icons.unarchive_outlined, color: Colors.green),
                                  tooltip: 'Restaurar',
                                  onPressed: () {
                                    for (var tx in txs) {
                                      appState.unarchiveTransaction(tx.id);
                                    }
                                    setStateModal(() {});
                                    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$name restaurado.')));
                                  },
                                ),
                                IconButton(
                                  icon: const Icon(Icons.delete_forever, color: Colors.redAccent),
                                  tooltip: 'Eliminar definitivamente',
                                  onPressed: () {
                                    showDialog(
                                      context: context,
                                      builder: (ctx2) => AlertDialog(
                                        backgroundColor: const Color(0xFF1E1E1E),
                                        title: const Text('Eliminar Definitivamente'),
                                        content: Text('¿Deseas eliminar todo el historial de $name permanentemente?'),
                                        actions: [
                                          TextButton(onPressed: () => Navigator.pop(ctx2), child: const Text('Cancelar')),
                                          ElevatedButton(
                                            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF800020)),
                                            onPressed: () {
                                              for (var tx in txs) {
                                                appState.deleteTransaction(tx.id);
                                              }
                                              Navigator.pop(ctx2);
                                              setStateModal(() {});
                                            },
                                            child: const Text('Eliminar'),
                                          ),
                                        ],
                                      ),
                                    );
                                  },
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                ),
              ],
            ),
          );
        }
      ),
    );
  }

  void _shareTotalOnWhatsApp(String name, String? phone, List<ClientTransaction> txs, double total) async {
    Map<String, double> groupedBal = {};
    for (var tx in txs) {
      if (tx.balance > 0) {
        final k = tx.product.name.toUpperCase();
        groupedBal[k] = (groupedBal[k] ?? 0) + tx.balance;
      }
    }
    String itemsMsg = "";
    groupedBal.forEach((k, v) {
      itemsMsg += "- $k: ${formatCurrency.format(v)} pendiente\n";
    });
    
    final String message = "📊 *ESTADO DE CUENTA - NUSETOS* 📊\n\n"
        "Hola *${name}*, aquí tienes el resumen de tus compras:\n\n"
        "$itemsMsg\n"
        "💰 *DEUDA TOTAL:* ${formatCurrency.format(total)}\n\n"
        "¡Gracias por tu confianza!\n"
        "_Gestionado con NUSETOS_";

    final String encodedMsg = Uri.encodeComponent(message);
    final String url = phone != null && phone.isNotEmpty
        ? "whatsapp://send?phone=$phone&text=$encodedMsg"
        : "whatsapp://send?text=$encodedMsg";

    if (await canLaunchUrl(Uri.parse(url))) {
      await launchUrl(Uri.parse(url));
    } else {
      final String webUrl = "https://wa.me/${phone ?? ""}?text=$encodedMsg";
      await launchUrl(Uri.parse(webUrl), mode: LaunchMode.externalApplication);
    }
  }
}

// --- DASHBOARD SCREEN ---

class DashboardScreen extends StatefulWidget {
  const DashboardScreen({super.key});

  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends State<DashboardScreen> {
  @override
  void initState() {
    super.initState();
    print('DASHBOARD INIT INICIADO');
    Future.delayed(Duration.zero, () async {
      if (mounted) setState(() => BcvService.isLoading = true);
      await BcvService.fetchRate();
      if (mounted) setState(() {});
    });
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: appState,
      builder: (context, child) {
        return SingleChildScrollView(
          padding: const EdgeInsets.all(16.0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text('FLUJO DE CAJA', style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold, letterSpacing: 1.5)),
                  IconButton(
                    icon: const Icon(Icons.refresh_outlined, color: Colors.grey, size: 20),
                    onPressed: () => _showResetConfirmation(context),
                    tooltip: 'Reiniciar Estadísticas',
                  ),
                ],
              ),
              const SizedBox(height: 16),
              _buildPeriodSelector(),
              const SizedBox(height: 16),
              _buildSummaryCards(),
              const SizedBox(height: 24),
              const Row(
                children: [
                  Icon(Icons.bar_chart, color: Colors.grey, size: 20),
                  SizedBox(width: 8),
                  Text('Balance Ventas vs Compras', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Colors.grey)),
                ],
              ),
              const SizedBox(height: 16),
              _buildChart(),
              const SizedBox(height: 24),
              // --- BCV RATE INDICATOR ---
              _buildBcvHeader(),
              const SizedBox(height: 12),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  _buildActionBtn(
                    context, 
                    icon: Icons.shopping_cart_outlined, 
                    label: 'Compra', 
                    onTap: () => _showNewPurchaseDialog(context)
                  ),
                  const SizedBox(width: 16),
                  _buildActionBtn(
                    context, 
                    icon: Icons.inventory_2_outlined, 
                    label: 'Inventario', 
                    onTap: () => _showInventoryDialog(context)
                  ),
                ],
              ),
              const SizedBox(height: 32),
              const Text('Últimas Compras', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
              const SizedBox(height: 12),
              if (appState.purchases.isEmpty)
                const Center(child: Text('No hay registros de compras', style: TextStyle(color: Colors.grey, fontSize: 12)))
              else
                ...appState.filteredPurchases.reversed.take(5).map((p) => ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const CircleAvatar(backgroundColor: Color(0xFF1E1E1E), child: Icon(Icons.shopping_bag_outlined, color: Color(0xFF007BFF), size: 20)),
                  title: Text(p.productName, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold)),
                  subtitle: Text('${DateFormat('dd/MM HH:mm').format(p.date)} | Prov: ${p.provider ?? 'N/A'}', style: const TextStyle(fontSize: 10)),
                  trailing: Text(formatCurrency.format(p.amount), style: const TextStyle(fontWeight: FontWeight.bold, color: Color(0xFFD50000))),
                )),
            ],
          ),
        );
      }
    );
  }

  Widget _buildBcvHeader() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      decoration: BoxDecoration(
        color: const Color(0xFF121212),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.white10),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Icon(Icons.currency_exchange, color: Color(0xFF00C853), size: 16),
          const SizedBox(width: 8),
          Text(
            BcvService.isLoading 
              ? 'Obteniendo tasa BCV...' 
              : 'BCV: ${BcvService.currentRate.toStringAsFixed(2)} Bs/\$',
            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: Colors.white70),
          ),
          const SizedBox(width: 4),
          if (BcvService.isLoading)
            const SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFF007BFF)))
          else
            IconButton(
              icon: const Icon(Icons.refresh, size: 14, color: Color(0xFF007BFF)),
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(),
              onPressed: () async {
                setState(() => BcvService.isLoading = true);
                bool ok = await BcvService.fetchRate();
                if (mounted) {
                  setState(() {});
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(ok ? 'Tasa BCV actualizada: ${BcvService.currentRate} Bs' : 'Error al conectar con el servidor de tasas'),
                      backgroundColor: ok ? Colors.green : Colors.red,
                      duration: const Duration(seconds: 2),
                    )
                  );
                }
              },
            ),
        ],
      ),
    );
  }

  void _showResetConfirmation(BuildContext context) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1E1E1E),
        title: buildDialogTitle(ctx, 'Reiniciar Datos'),
        content: const Text('¿Estás seguro de que deseas borrar todo el historial de compras y ventas?\n\nEsta acción no se puede deshacer.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancelar', style: TextStyle(color: Colors.white70))),
          ElevatedButton(
            onPressed: () {
              appState.resetFinancialData();
              Navigator.pop(ctx);
              ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Estadísticas reiniciadas correctamente')));
            },
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF007BFF)),
            child: const Text('Borrar Todo'),
          ),
        ],
      ),
    );
  }

  Widget _buildPeriodSelector() {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: ['Hoy', 'Semana', 'Mes', 'Todo'].map((period) {
          bool isSelected = appState.selectedPeriod == period;
          return Padding(
            padding: const EdgeInsets.only(right: 8.0),
            child: ChoiceChip(
              label: Text(period),
              selected: isSelected,
              onSelected: (val) {
                if (val) appState.updatePeriod(period);
              },
              selectedColor: const Color(0xFF007BFF),
              labelStyle: TextStyle(color: isSelected ? Colors.white : Colors.grey),
            ),
          );
        }).toList(),
      ),
    );
  }

  Widget _buildSummaryCards() {
    return Column(
      children: [
        Row(
          children: [
            Expanded(child: _StatCard(title: 'Ingresos (Ventas)', amount: appState.totalPaymentsReceived, color: const Color(0xFF00C853))),
            const SizedBox(width: 12),
            Expanded(child: _StatCard(title: 'ROI', amount: appState.roi, color: const Color(0xFF007BFF), isPercentage: true)),
          ],
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(child: _StatCard(title: 'Egresos (Compras)', amount: appState.totalPurchasesAmount, color: Colors.orangeAccent)),
            const SizedBox(width: 12),
            Expanded(child: _StatCard(title: 'Utilidad Neta', amount: appState.netProfit, color: appState.netProfit >= 0 ? const Color(0xFF00C853) : const Color(0xFFD50000))),
          ],
        ),
      ],
    );
  }

  Widget _buildChart() {
    final payments = appState.totalPaymentsReceived;
    final purchases = appState.totalPurchasesAmount;
    
    final hasData = payments > 0 || purchases > 0;

    return Card(
      child: Container(
        height: 250,
        padding: const EdgeInsets.all(16),
        child: hasData 
        ? PieChart(
            PieChartData(
              sectionsSpace: 4,
              centerSpaceRadius: 40,
              sections: [
                PieChartSectionData(
                  color: const Color(0xFF00C853),
                  value: payments,
                  title: 'Ventas\n${(payments/(payments+purchases)*100).toStringAsFixed(1)}%',
                  radius: 60,
                  titleStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Colors.white),
                ),
                PieChartSectionData(
                  color: const Color(0xFFD50000),
                  value: purchases,
                  title: 'Compras\n${(purchases/(payments+purchases)*100).toStringAsFixed(1)}%',
                  radius: 50,
                  titleStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Colors.white),
                ),
              ],
            ),
          )
        : const Center(child: Text('Sin datos financieros')),
      ),
    );
  }

  Widget _buildActionBtn(BuildContext context, {required IconData icon, required String label, required VoidCallback onTap}) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        width: 105,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
        decoration: BoxDecoration(
          color: const Color(0xFF1A1A1A),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: const Color(0xFF007BFF).withOpacity(0.5)),
        ),
        child: Column(
          children: [
            Icon(icon, color: const Color(0xFF007BFF), size: 28),
            const SizedBox(height: 8),
            Text(label, style: const TextStyle(fontWeight: FontWeight.bold)),
          ],
        ),
      ),
    );
  }

  void _showNewPurchaseDialog(BuildContext context) {
    final nameCtrl = TextEditingController();
    final costCtrl = TextEditingController();
    final qtyCtrl = TextEditingController();
    final providerCtrl = TextEditingController();
    String costCurrency = '\$';
    String selectedUnit = 'U';

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF121212),
        title: buildDialogTitle(ctx, 'Nueva Compra (Entrada)'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Autocomplete<String>(
                optionsBuilder: (textEditingValue) {
                  return appState.products
                      .map((p) => p.name)
                      .where((name) => name.toLowerCase().contains(textEditingValue.text.toLowerCase()));
                },
                onSelected: (val) => nameCtrl.text = val,
                fieldViewBuilder: (context, controller, focusNode, onFieldSubmitted) {
                  return TextField(
                    controller: controller,
                    focusNode: focusNode,
                    decoration: const InputDecoration(labelText: 'Nombre del Producto', prefixIcon: Icon(Icons.search)),
                    onChanged: (val) => nameCtrl.text = val,
                  );
                },
              ),
              const SizedBox(height: 12),
              StatefulBuilder(
                builder: (context, setStateModal) {
                  return Column(
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: costCtrl,
                              onChanged: (_) => setStateModal(() {}),
                              decoration: InputDecoration(
                                labelText: 'Costo Unit.',
                                suffixIcon: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 8),
                                  child: DropdownButtonHideUnderline(
                                    child: DropdownButton<String>(
                                      value: costCurrency,
                                      isDense: true,
                                      dropdownColor: const Color(0xFF1E1E1E),
                                      items: ['\$', 'Bs'].map((c) => DropdownMenuItem(value: c, child: Text(c, style: const TextStyle(fontWeight: FontWeight.bold)))).toList(),
                                      onChanged: (val) {
                                        setStateModal(() => costCurrency = val!);
                                      },
                                    ),
                                  ),
                                ),
                              ),
                              keyboardType: const TextInputType.numberWithOptions(decimal: true),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: TextField(
                              controller: qtyCtrl,
                              onChanged: (_) => setStateModal(() {}),
                              decoration: InputDecoration(
                                labelText: 'Cantidad',
                                suffixIcon: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 8),
                                  child: DropdownButtonHideUnderline(
                                    child: DropdownButton<String>(
                                      value: selectedUnit,
                                      isDense: true,
                                      dropdownColor: const Color(0xFF1E1E1E),
                                      items: ['kg', 'gr', 'U', 'paq', 'otro'].map((u) => DropdownMenuItem(value: u, child: Text(u, style: const TextStyle(fontWeight: FontWeight.bold)))).toList(),
                                      onChanged: (val) {
                                        setStateModal(() => selectedUnit = val!);
                                      },
                                    ),
                                  ),
                                ),
                              ),
                              keyboardType: const TextInputType.numberWithOptions(decimal: true),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: const Color(0xFF2A2A2A),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: Colors.white12),
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            const Text('Total:', style: TextStyle(fontSize: 16, color: Colors.grey)),
                            Text(
                              '$costCurrency ${((double.tryParse(costCtrl.text) ?? 0) * (double.tryParse(qtyCtrl.text) ?? 0)).toStringAsFixed(2)}',
                              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.greenAccent),
                            ),
                          ],
                        ),
                      ),
                    ],
                  );
                }
              ),
              const SizedBox(height: 12),
              TextField(
                controller: providerCtrl,
                decoration: const InputDecoration(labelText: 'Proveedor (Opcional)', prefixIcon: Icon(Icons.business)),
                textCapitalization: TextCapitalization.words,
              ),
            ],
          ),
        ),
        actions: [
          ElevatedButton(
            onPressed: () {
              final cost = double.tryParse(costCtrl.text) ?? 0;
              final qty = double.tryParse(qtyCtrl.text) ?? 0;
              if (nameCtrl.text.isNotEmpty && cost > 0 && qty > 0) {
                appState.addPurchase(nameCtrl.text, cost, costCurrency, qty, selectedUnit, providerCtrl.text);
                Navigator.pop(ctx);
                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Compra registrada e inventario actualizado')));
              } else {
                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Complete los campos obligatorios')));
              }
            },
            child: const Text('Registrar Compra'),
          ),
        ],
      ),
    );
  }

    void _showInventoryDialog(BuildContext context) {
      bool isEditing = false;
      Set<String> selectedForDelete = {};
      // Map para guardar los controladores de cada producto: {id: {name: ctrl, cost: ctrl, stock: ctrl, unit: value, currency: value}}
      Map<String, Map<String, dynamic>> ctrls = {};

      showDialog(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => StatefulBuilder(
          builder: (context, setModalState) {
            return AlertDialog(
              backgroundColor: const Color(0xFF121212),
              title: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text('Inventario', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (selectedForDelete.isNotEmpty)
                        IconButton(
                          icon: Badge(
                            label: Text('${selectedForDelete.length}'),
                            backgroundColor: Colors.red,
                            child: const Icon(Icons.delete_sweep, color: Color(0xFFD50000)),
                          ),
                          onPressed: () async {
                            bool ok = await _authenticateUser(context);
                            if (ok) {
                              bool? confirmPermanent = await showDialog<bool>(
                                context: context,
                                builder: (c) => AlertDialog(
                                  backgroundColor: const Color(0xFF1E1E1E),
                                  title: const Text('¿Eliminar definitivamente?', style: TextStyle(color: Colors.white)),
                                  content: Text('Esto eliminará ${selectedForDelete.length} productos del inventario y del catálogo permanentemente.'),
                                  actions: [
                                    TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Solo Archivar')),
                                    ElevatedButton(
                                      onPressed: () => Navigator.pop(c, true),
                                      style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
                                      child: const Text('Eliminar Todo'),
                                    ),
                                  ],
                                ),
                              );
                              
                              if (confirmPermanent != null) {
                                for (var id in selectedForDelete) {
                                  appState.deleteProduct(id, force: confirmPermanent);
                                }
                                setModalState(() => selectedForDelete.clear());
                                ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                                  content: Text(confirmPermanent ? 'Productos eliminados permanentemente' : 'Productos archivados'),
                                ));
                              }
                            } else {
                              ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Autenticación Fallida')));
                            }
                          },
                        ),
                      IconButton(
                        icon: Icon(isEditing ? Icons.lock_open : Icons.lock_outline, color: const Color(0xFF007BFF)),
                        onPressed: () async {
                          if (!isEditing) {
                            bool ok = await _authenticateUser(context);
                            if (ok) {
                              setModalState(() {
                                isEditing = true;
                                for (var p in appState.products) {
                                  // Find last purchase for this product
                                  final lastPurchases = appState.purchases.where(
                                    (pu) => pu.productName.toLowerCase() == p.name.toLowerCase()
                                  ).toList();
                                  lastPurchases.sort((a, b) => b.date.compareTo(a.date));
                                  final lastP = lastPurchases.isNotEmpty ? lastPurchases.first : null;
                                  ctrls[p.id] = {
                                    'name': TextEditingController(text: p.name),
                                    'cost': TextEditingController(text: (lastP?.costPerUnit ?? p.cost).toString()),
                                    'stock': TextEditingController(text: p.stock.toString()),
                                    'unit': ['kg', 'gr', 'U', 'paq', 'otro'].contains(p.unit) ? p.unit : 'otro',
                                    'currency': ['\$', 'Bs'].contains(p.costCurrency) ? p.costCurrency : '\$',
                                  };
                                }
                              });
                              ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Modo Edición Activado')));
                            } else {
                              ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Autenticación Fallida')));
                            }
                          } else {
                            setModalState(() => isEditing = false);
                          }
                        },
                      ),
                    ],
                  ),
                ],
              ),
              content: SizedBox(
                width: double.maxFinite,
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.6),
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: appState.products.length,
                    itemBuilder: (context, index) {
                      final p = appState.products[index];
                      // Find last purchase for this product
                      final lastPurchases = appState.purchases.where(
                        (pu) => pu.productName.toLowerCase() == p.name.toLowerCase()
                      ).toList();
                      lastPurchases.sort((a, b) => b.date.compareTo(a.date));
                      final lastPurchase = lastPurchases.isNotEmpty ? lastPurchases.first : null;

                      if (isEditing && ctrls.containsKey(p.id)) {
                        return Padding(
                          padding: const EdgeInsets.symmetric(vertical: 12.0),
                          child: Container(
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: Colors.white.withOpacity(0.03),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: Colors.white10),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text('Editando: ${p.name.toUpperCase()}', style: const TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Color(0xFF007BFF))),
                                if (lastPurchase != null)
                                  Text('(Última compra: ${DateFormat('dd/MM/yyyy').format(lastPurchase.date)})', style: const TextStyle(fontSize: 9, color: Colors.grey)),
                                const SizedBox(height: 12),
                                TextField(
                                  controller: ctrls[p.id]!['name'],
                                  decoration: const InputDecoration(labelText: 'Nombre Comercial', isDense: true),
                                  style: const TextStyle(fontSize: 14),
                                ),
                                const SizedBox(height: 16),
                                Row(
                                  children: [
                                    Expanded(
                                      child: TextField(
                                        controller: ctrls[p.id]!['cost'],
                                        decoration: InputDecoration(
                                          labelText: 'Costo', 
                                          isDense: true, 
                                          suffixIcon: Padding(
                                            padding: const EdgeInsets.only(right: 8),
                                            child: DropdownButtonHideUnderline(
                                              child: DropdownButton<String>(
                                                value: (['\$', 'Bs'].contains(ctrls[p.id]!['currency'])) ? ctrls[p.id]!['currency'] : '\$',
                                                isDense: true,
                                                dropdownColor: const Color(0xFF121212),
                                                style: const TextStyle(fontSize: 13, color: Color(0xFF007BFF), fontWeight: FontWeight.bold),
                                                items: ['\$', 'Bs'].map((c) => DropdownMenuItem(value: c, child: Text(c))).toList(),
                                                onChanged: (val) => setModalState(() => ctrls[p.id]!['currency'] = val),
                                              ),
                                            ),
                                          ),
                                          contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
                                        ),
                                        keyboardType: const TextInputType.numberWithOptions(decimal: true),
                                        style: const TextStyle(fontSize: 15),
                                      ),
                                    ),
                                    const SizedBox(width: 12),
                                    Expanded(
                                      child: TextField(
                                        controller: ctrls[p.id]!['stock'],
                                        decoration: InputDecoration(
                                          labelText: 'Stock', 
                                          isDense: true,
                                          suffixIcon: Padding(
                                            padding: const EdgeInsets.only(right: 8),
                                            child: DropdownButtonHideUnderline(
                                              child: DropdownButton<String>(
                                                value: (['kg', 'gr', 'U', 'paq', 'otro'].contains(ctrls[p.id]!['unit'])) ? ctrls[p.id]!['unit'] : 'otro',
                                                isDense: true,
                                                dropdownColor: const Color(0xFF121212),
                                                style: const TextStyle(fontSize: 13, color: Color(0xFF007BFF), fontWeight: FontWeight.bold),
                                                items: ['kg', 'gr', 'U', 'paq', 'otro'].map((u) => DropdownMenuItem(value: u, child: Text(u))).toList(),
                                                onChanged: (val) => setModalState(() => ctrls[p.id]!['unit'] = val),
                                              ),
                                            ),
                                          ),
                                          contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
                                        ),
                                        keyboardType: const TextInputType.numberWithOptions(decimal: true),
                                        style: const TextStyle(fontSize: 15),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        );
                      }
                      // Non-editing mode: expandable tile with last purchase info + checkbox for multi-select
                      return Theme(
                        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
                        child: ExpansionTile(
                          tilePadding: EdgeInsets.zero,
                          leading: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Checkbox(
                                value: selectedForDelete.contains(p.id),
                                onChanged: (val) {
                                  setModalState(() {
                                    if (val == true) {
                                      selectedForDelete.add(p.id);
                                    } else {
                                      selectedForDelete.remove(p.id);
                                    }
                                  });
                                },
                                activeColor: const Color(0xFF007BFF),
                                side: const BorderSide(color: Colors.grey),
                                visualDensity: VisualDensity.compact,
                              ),
                              Icon(p.icon, color: p.stock <= 0 ? const Color(0xFFD50000) : const Color(0xFF00C853), size: 20),
                            ],
                          ),
                          title: Text(p.name, style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: p.stock <= 0 ? const Color(0xFFD50000) : Colors.white)),
                          subtitle: Text('Stock: ${p.stock} ${p.unit} | Costo: ${formatCurrency.format(p.cost)}', style: const TextStyle(fontSize: 11)),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (p.isArchived)
                                Container(
                                  margin: const EdgeInsets.only(right: 8),
                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                  decoration: BoxDecoration(color: Colors.orange.withOpacity(0.2), borderRadius: BorderRadius.circular(4)),
                                  child: const Text('ARCHIVADO', style: TextStyle(fontSize: 8, fontWeight: FontWeight.bold, color: Colors.orange)),
                                ),
                              if (p.stock <= 0) 
                                const Text('SIN STOCK', style: TextStyle(color: Color(0xFFD50000), fontSize: 8, fontWeight: FontWeight.bold)),
                              const SizedBox(width: 4),
                              const Icon(Icons.expand_more, size: 18, color: Colors.grey),
                            ],
                          ),
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(left: 16, right: 16, bottom: 12),
                              child: Container(
                                width: double.infinity,
                                padding: const EdgeInsets.all(12),
                                decoration: BoxDecoration(
                                  color: Colors.white.withOpacity(0.03),
                                  borderRadius: BorderRadius.circular(8),
                                  border: Border.all(color: Colors.white10),
                                ),
                                child: lastPurchases.isNotEmpty
                                  ? Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text('HISTORIAL DE COMPRAS (${lastPurchases.length})', style: const TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Colors.grey, letterSpacing: 1)),
                                        const SizedBox(height: 8),
                                        ...lastPurchases.map((purchase) => Padding(
                                          padding: const EdgeInsets.only(bottom: 10),
                                          child: Container(
                                            padding: const EdgeInsets.all(10),
                                            decoration: BoxDecoration(
                                              color: Colors.white.withOpacity(0.03),
                                              borderRadius: BorderRadius.circular(8),
                                              border: Border.all(color: purchase == lastPurchases.first ? const Color(0xFF007BFF).withOpacity(0.4) : Colors.white10),
                                            ),
                                            child: Column(
                                              crossAxisAlignment: CrossAxisAlignment.start,
                                              children: [
                                                Row(
                                                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                                  children: [
                                                    Row(
                                                      children: [
                                                        Icon(Icons.calendar_today, size: 12, color: purchase == lastPurchases.first ? const Color(0xFF007BFF) : Colors.grey),
                                                        const SizedBox(width: 4),
                                                        Text(DateFormat('dd/MM/yyyy').format(purchase.date), style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: purchase == lastPurchases.first ? Colors.white : Colors.white70)),
                                                      ],
                                                    ),
                                                    if (purchase == lastPurchases.first)
                                                      Container(
                                                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                                        decoration: BoxDecoration(color: const Color(0xFF007BFF).withOpacity(0.2), borderRadius: BorderRadius.circular(4)),
                                                        child: const Text('ÚLTIMA', style: TextStyle(fontSize: 8, fontWeight: FontWeight.bold, color: Color(0xFF007BFF))),
                                                      ),
                                                  ],
                                                ),
                                                const SizedBox(height: 4),
                                                Row(
                                                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                                  children: [
                                                    Text('${purchase.quantity} ${purchase.unit} × ${purchase.costCurrency}${purchase.costPerUnit}', style: const TextStyle(fontSize: 11, color: Colors.white70)),
                                                    Text('${purchase.costCurrency} ${purchase.amount.toStringAsFixed(2)}', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF00C853))),
                                                  ],
                                                ),
                                                if (purchase.provider != null && purchase.provider!.isNotEmpty)
                                                  Text('Prov: ${purchase.provider}', style: const TextStyle(fontSize: 10, color: Colors.grey)),
                                              ],
                                            ),
                                          ),
                                        )),
                                      ],
                                    )
                                  : const Text('No hay compras registradas', style: TextStyle(fontSize: 12, color: Colors.grey)),
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ),
              actions: [
                TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cerrar')),
                if (isEditing)
                  ElevatedButton(
                    onPressed: () {
                      for (var p in appState.products) {
                        if (ctrls.containsKey(p.id)) {
                          final newName = ctrls[p.id]!['name']!.text;
                          final newCost = double.tryParse(ctrls[p.id]!['cost']!.text) ?? p.cost;
                          final newStock = double.tryParse(ctrls[p.id]!['stock']!.text) ?? p.stock;
                          final newUnit = ctrls[p.id]!['unit'];
                          final newCurrency = ctrls[p.id]!['currency'];
                          
                          // Actualizar en el estado
                          p.name = newName;
                          p.cost = newCost;
                          p.stock = newStock;
                          p.unit = newUnit;
                          p.costCurrency = newCurrency;

                          // Also update the last purchase record if exists
                          final lastPurchases = appState.purchases.where(
                            (pu) => pu.productName.toLowerCase() == newName.toLowerCase() || pu.productId == p.id
                          ).toList();
                          lastPurchases.sort((a, b) => b.date.compareTo(a.date));
                          if (lastPurchases.isNotEmpty) {
                            final lp = lastPurchases.first;
                            // Update cost per unit and currency in the last purchase
                            appState.purchases[appState.purchases.indexOf(lp)] = Purchase(
                              id: lp.id,
                              productId: lp.productId,
                              productName: newName,
                              amount: newCost * lp.quantity,
                              costPerUnit: newCost,
                              costCurrency: newCurrency,
                              quantity: lp.quantity,
                              unit: newUnit,
                              provider: lp.provider,
                              date: lp.date,
                            );
                          }
                        }
                      }
                      appState.saveData();
                      appState.notifyListeners();
                      setModalState(() => isEditing = false);
                      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Cambios guardados con éxito')));
                    },
                    style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF007BFF)),
                    child: const Text('Guardar Cambios'),
                  ),
              ],
            );
          }
        ),
      );
    }
}

class _StatCard extends StatelessWidget {
  final String title;
  final double amount;
  final Color color;
  final bool isPercentage;

  const _StatCard({required this.title, required this.amount, required this.color, this.isPercentage = false});

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          children: [
            Text(title, style: const TextStyle(fontSize: 12, color: Colors.grey)),
            const SizedBox(height: 8),
            Text(
              isPercentage ? '${amount.toStringAsFixed(1)}%' : formatCurrency.format(amount),
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: color),
            ),
          ],
        ),
      ),
    );
  }
}

// --- NOTES SCREEN ---

class NotesScreen extends StatefulWidget {
  const NotesScreen({super.key});

  @override
  State<NotesScreen> createState() => _NotesScreenState();
}

class _NotesScreenState extends State<NotesScreen> {
  String _calcDisplay = '0';
  String _calcExpression = '';
  double? _calcResult;
  String _calcOperator = '';
  bool _calcNewNumber = true;

  void _showCalculator(BuildContext context) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF1E1E1E),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (ctx) => StatefulBuilder(
        builder: (context, setStateCalc) {
          Widget calcButton(String text, {Color? color, Color? textColor, int flex = 1}) {
            return Expanded(
              flex: flex,
              child: Padding(
                padding: const EdgeInsets.all(4),
                child: ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: color ?? const Color(0xFF2A2A2A),
                    foregroundColor: textColor ?? Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 18),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                  onPressed: () {
                    setStateCalc(() {
                      if (text == 'C') {
                        _calcDisplay = '0';
                        _calcExpression = '';
                        _calcResult = null;
                        _calcOperator = '';
                        _calcNewNumber = true;
                      } else if (text == '⌫') {
                        if (_calcDisplay.length > 1) {
                          _calcDisplay = _calcDisplay.substring(0, _calcDisplay.length - 1);
                        } else {
                          _calcDisplay = '0';
                          _calcNewNumber = true;
                        }
                      } else if (['+', '-', '×', '÷', '%'].contains(text)) {
                        _calcResult = double.tryParse(_calcDisplay);
                        _calcOperator = text;
                        _calcExpression = '$_calcDisplay $text ';
                        _calcNewNumber = true;
                      } else if (text == '=') {
                        final second = double.tryParse(_calcDisplay) ?? 0;
                        final first = _calcResult ?? 0;
                        double result = 0;
                        switch (_calcOperator) {
                          case '+': result = first + second; break;
                          case '-': result = first - second; break;
                          case '×': result = first * second; break;
                          case '÷': result = second != 0 ? first / second : 0; break;
                          case '%': result = (first * second) / 100; break;
                        }
                        _calcExpression = '$_calcExpression$_calcDisplay = ';
                        _calcDisplay = result == result.toInt().toDouble() ? result.toInt().toString() : result.toStringAsFixed(4);
                        _calcResult = null;
                        _calcOperator = '';
                        _calcNewNumber = true;
                      } else if (text == '.') {
                        if (!_calcDisplay.contains('.')) {
                          _calcDisplay += '.';
                          _calcNewNumber = false;
                        }
                      } else {
                        if (_calcNewNumber) {
                          _calcDisplay = text;
                          _calcNewNumber = false;
                        } else {
                          _calcDisplay += text;
                        }
                      }
                    });
                  },
                  child: Text(text, style: TextStyle(fontSize: text == '⌫' ? 18 : 20, fontWeight: FontWeight.bold)),
                ),
              ),
            );
          }

          return SizedBox(
            height: MediaQuery.of(context).size.height * 0.7,
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.all(16.0),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text('Calculadora', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                      IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.pop(ctx)),
                    ],
                  ),
                ),
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.symmetric(horizontal: 16),
                  padding: const EdgeInsets.all(20),
                  decoration: BoxDecoration(
                    color: const Color(0xFF2A2A2A),
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(_calcExpression, style: const TextStyle(fontSize: 14, color: Colors.grey), maxLines: 1, overflow: TextOverflow.ellipsis),
                      const SizedBox(height: 4),
                      Text(_calcDisplay, style: const TextStyle(fontSize: 36, fontWeight: FontWeight.bold, color: Colors.white), maxLines: 1, overflow: TextOverflow.ellipsis),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Column(
                      children: [
                        Row(children: [calcButton('C', color: const Color(0xFF800020)), calcButton('⌫', color: const Color(0xFF3A3A3A)), calcButton('%', color: const Color(0xFF3A3A3A)), calcButton('÷', color: Colors.orange.shade800)]),
                        Row(children: [calcButton('7'), calcButton('8'), calcButton('9'), calcButton('×', color: Colors.orange.shade800)]),
                        Row(children: [calcButton('4'), calcButton('5'), calcButton('6'), calcButton('-', color: Colors.orange.shade800)]),
                        Row(children: [calcButton('1'), calcButton('2'), calcButton('3'), calcButton('+', color: Colors.orange.shade800)]),
                        Row(children: [calcButton('0', flex: 2), calcButton('.'), calcButton('=', color: const Color(0xFF800020))]),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          );
        }
      ),
    );
  }

  void _showNoteForm(BuildContext context, Note? note) {
    final titleCtrl = TextEditingController(text: note?.title ?? '');
    final contentCtrl = TextEditingController(text: note?.content ?? '');
    Color selectedColor = note?.color ?? const Color(0xFF1E1E1E);

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF1E1E1E),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (ctx) => StatefulBuilder(
        builder: (context, setState) {
          return Padding(
            padding: EdgeInsets.only(
              bottom: MediaQuery.of(context).viewInsets.bottom,
              left: 20, right: 20, top: 20
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(note == null ? 'Nueva Nota' : 'Editar Nota', style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
                      IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.pop(ctx)),
                    ],
                  ),
                  const SizedBox(height: 16),
                  TextField(
                    controller: titleCtrl,
                    decoration: const InputDecoration(labelText: 'Título'),
                    textCapitalization: TextCapitalization.sentences,
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: contentCtrl,
                    maxLines: 5,
                    decoration: const InputDecoration(labelText: 'Contenido'),
                    textCapitalization: TextCapitalization.sentences,
                  ),
                  const SizedBox(height: 16),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      const Color(0xFF1E1E1E),
                      const Color(0xFF800020),
                      Colors.indigo.shade900,
                      Colors.teal.shade900,
                      Colors.brown.shade800,
                    ].map((c) => GestureDetector(
                      onTap: () => setState(() => selectedColor = c),
                      child: Container(
                        width: 40, height: 40,
                        decoration: BoxDecoration(
                          color: c,
                          shape: BoxShape.circle,
                          border: Border.all(color: selectedColor == c ? Colors.white : Colors.transparent, width: 2),
                        ),
                      ),
                    )).toList(),
                  ),
                  const SizedBox(height: 24),
                  ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF800020),
                      padding: const EdgeInsets.symmetric(vertical: 16),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                    ),
                    onPressed: () {
                      if (titleCtrl.text.isNotEmpty || contentCtrl.text.isNotEmpty) {
                        if (note == null) {
                          appState.addNote(titleCtrl.text, contentCtrl.text, selectedColor);
                        } else {
                          appState.updateNote(note.id, titleCtrl.text, contentCtrl.text, selectedColor);
                        }
                        Navigator.pop(ctx);
                      }
                    },
                    child: Text(note == null ? 'Guardar Nota' : 'Guardar Cambios'),
                  ),
                  const SizedBox(height: 20),
                ],
              ),
            ),
          );
        }
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: appState,
      builder: (context, child) {
        return Scaffold(
          backgroundColor: Colors.transparent,
          floatingActionButton: FloatingActionButton(
            backgroundColor: const Color(0xFF2A2A2A),
            foregroundColor: Colors.white,
            onPressed: () => _showNoteForm(context, null),
            child: const Icon(Icons.note_add_outlined),
          ),
          body: CustomScrollView(
            slivers: [
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 8, 0),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      IconButton(
                        icon: const Icon(Icons.calculate_outlined, color: Colors.white, size: 28),
                        tooltip: 'Calculadora',
                        onPressed: () => _showCalculator(context),
                      ),
                    ],
                  ),
                ),
              ),
              if (appState.notes.isEmpty)
                const SliverFillRemaining(
                  hasScrollBody: false,
                  child: Center(
                    child: Padding(
                      padding: EdgeInsets.all(24),
                      child: Text('No has agregado notas aún', style: TextStyle(color: Colors.grey)),
                    ),
                  ),
                )
              else
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 88),
                  sliver: SliverGrid(
                    gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: 2,
                      crossAxisSpacing: 12,
                      mainAxisSpacing: 12,
                      childAspectRatio: 0.85,
                    ),
                    delegate: SliverChildBuilderDelegate(
                      (context, index) {
                        final note = appState.notes[index];
                        return GestureDetector(
                          onTap: () => _showNoteForm(context, note),
                          child: Dismissible(
                            key: Key(note.id),
                            direction: DismissDirection.endToStart,
                            background: Container(
                              decoration: BoxDecoration(color: const Color(0xFF800020), borderRadius: BorderRadius.circular(16)),
                              alignment: Alignment.centerRight,
                              padding: const EdgeInsets.symmetric(horizontal: 20),
                              child: const Icon(Icons.delete_outline, color: Colors.white),
                            ),
                            onDismissed: (_) => appState.deleteNote(note.id),
                            child: Container(
                              padding: const EdgeInsets.all(16),
                              decoration: BoxDecoration(
                                color: note.color,
                                borderRadius: BorderRadius.circular(16),
                                border: note.color.value == 0xFF1E1E1E ? Border.all(color: Colors.white12) : null,
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    note.title,
                                    style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                                    maxLines: 2, overflow: TextOverflow.ellipsis,
                                  ),
                                  const SizedBox(height: 8),
                                  Expanded(
                                    child: Text(
                                      note.content,
                                      style: const TextStyle(fontSize: 13, color: Colors.white70),
                                      overflow: TextOverflow.fade,
                                    ),
                                  ),
                                  const SizedBox(height: 8),
                                  Text(
                                    DateFormat('dd MMM yyyy').format(note.date),
                                    style: const TextStyle(fontSize: 10, color: Colors.grey),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                      childCount: appState.notes.length,
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}
