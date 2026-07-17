import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:llamadart/llamadart.dart';
import 'package:path_provider/path_provider.dart';
import 'package:http/http.dart' as http;
import 'package:whisper_ggml/whisper_ggml.dart';
import 'package:record/record.dart';
import 'package:permission_handler/permission_handler.dart';
import 'dart:io';
import 'dart:convert';

void main() {
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Agente de Ventas',
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: const Color(0xFF181825),
        colorScheme: const ColorScheme.dark(primary: Color(0xFF89B4FA)),
      ),
      home: const VentasPage(),
    );
  }
}

class AgentStep {
  final String type;
  final Map<String, dynamic> data;
  const AgentStep(this.type, this.data);
}

class ChatEntry {
  final bool isUser;
  final String text;
  final List<AgentStep> steps;
  const ChatEntry({
    required this.isUser,
    required this.text,
    this.steps = const [],
  });
}

class VentasPage extends StatefulWidget {
  const VentasPage({super.key});
  @override
  State<VentasPage> createState() => _VentasPageState();
}

class _VentasPageState extends State<VentasPage> {
  static const _baseUrl =
      'https://e10nbnzp20.execute-api.us-east-1.amazonaws.com/dev';
  static const _hfToken = String.fromEnvironment('HF_TOKEN');
  static const _tenant = 1;

  final List<String> _ejemplos = [
    "registrar cliente Maria Garcia telefono 70012345",
    "crear empresa TechStore y agregar producto Mouse precio compra 50 venta 100 stock 10",
    "crear cliente Juan Perez y registrar venta al cliente 1 de 3 unidades del producto 3 a precio 15 y registrar compra al proveedor ABC de 5 unidades del producto 2 a precio 10",
    "listar todos los clientes",
    "crear cliente Ana Lopez y agregar producto Leche precio compra 5 venta 8 stock 200",
    "crear cliente Sofia Ramirez telefono 75432109 y agregar producto Pepsi precio compra 6 venta 10 stock 50 y registrar compra al proveedor DistribuidorBolivia de 20 unidades del producto 1 a precio 5",
  ];

  final TextEditingController _controller = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  late LlamaEngine _engine;
  late ChatSession _session;
  String _estado = 'Presiona Inicializar';
  bool _cargando = false;
  bool _modeloCargado = false;
  String _modelPath = '';
  final List<AgentStep> _steps = [];
  final List<ChatEntry> _chat = [];

  final WhisperController _whisperCtrl = WhisperController();
  AudioRecorder? _audioRecorder;
  bool _grabando = false;
  bool _whisperListo = false;

  String _systemPrompt = '';

  Future<Map<String, dynamic>> _callBackend(
    String method,
    String endpoint, {
    Map<String, dynamic>? body,
    Map<String, dynamic>? params,
  }) async {
    String url = '$_baseUrl$endpoint';
    if (params != null && params.isNotEmpty) {
      url += '?${params.entries.map((e) => '${e.key}=${e.value}').join('&')}';
    }
    final headers = {'Content-Type': 'application/json'};
    http.Response response;
    switch (method) {
      case 'POST':
        response = await http.post(
          Uri.parse(url),
          headers: headers,
          body: jsonEncode(body),
        );
        break;
      case 'PUT':
        response = await http.put(
          Uri.parse(url),
          headers: headers,
          body: jsonEncode(body),
        );
        break;
      case 'PATCH':
        response = await http.patch(
          Uri.parse(url),
          headers: headers,
          body: jsonEncode(body),
        );
        break;
      case 'DELETE':
        response = await http.delete(Uri.parse(url), headers: headers);
        break;
      default:
        response = await http.get(Uri.parse(url), headers: headers);
    }
    return {
      'statusCode': response.statusCode,
      'body': jsonDecode(response.body),
    };
  }

  List<ToolDefinition> get _tools => [
    ToolDefinition(
      name: 'crear_cliente',
      description:
          'Crea y registra un NUEVO cliente que aún no existe. Usar con verbos: agregar, crear, registrar, nuevo.',
      parameters: [
        ToolParam.string(
          'nombre',
          description: 'Nombre del cliente',
          required: true,
        ),
        ToolParam.string(
          'apellido',
          description: 'Apellido del cliente',
          required: true,
        ),
        ToolParam.string(
          'telefono',
          description: 'Teléfono del cliente (opcional)',
        ),
        ToolParam.integer(
          'id_tenant',
          description: 'ID de la empresa (por defecto $_tenant)',
        ),
      ],
      handler: (p) => _callBackend(
        'POST',
        '/clientes',
        body: {
          'id_tenant': p.getInt('id_tenant') ?? _tenant,
          'nombre': p.getRequiredString('nombre'),
          'apellido': p.getRequiredString('apellido'),
          if (p.getString('telefono') != null)
            'telefono': p.getString('telefono'),
        },
      ),
    ),

    ToolDefinition(
      name: 'listar_clientes',
      description: 'Lista todos los clientes registrados',
      parameters: [
        ToolParam.integer(
          'id_tenant',
          description: 'ID de la empresa (por defecto $_tenant)',
        ),
      ],
      handler: (p) => _callBackend(
        'GET',
        '/clientes',
        params: {'id_tenant': p.getInt('id_tenant') ?? _tenant},
      ),
    ),

    ToolDefinition(
      name: 'actualizar_cliente',
      description:
          'Modifica datos de un cliente EXISTENTE. Requiere su ID. Usar solo con verbos: actualizar, modificar, cambiar, editar.',
      parameters: [
        ToolParam.integer('id', description: 'ID del cliente', required: true),
        ToolParam.string('nombre', description: 'Nuevo nombre (opcional)'),
        ToolParam.string('apellido', description: 'Nuevo apellido (opcional)'),
        ToolParam.string('telefono', description: 'Nuevo teléfono (opcional)'),
        ToolParam.string('email', description: 'Nuevo email (opcional)'),
        ToolParam.string(
          'direccion',
          description: 'Nueva dirección (opcional)',
        ),
        ToolParam.integer(
          'id_tenant',
          description: 'ID de la empresa (por defecto $_tenant)',
        ),
      ],
      handler: (p) {
        final id = p.getRequiredInt('id');
        final tenant = p.getInt('id_tenant') ?? _tenant;
        final body = <String, dynamic>{'id_tenant': tenant};

        final nombre = p.getString('nombre');
        final apellido = p.getString('apellido');
        final telefono = p.getString('telefono');
        final email = p.getString('email');
        final direccion = p.getString('direccion');

        if (nombre != null && nombre.isNotEmpty) body['nombre'] = nombre;
        if (apellido != null && apellido.isNotEmpty)
          body['apellido'] = apellido;
        if (telefono != null && telefono.isNotEmpty)
          body['telefono'] = telefono;
        if (email != null && email.isNotEmpty) body['email'] = email;
        if (direccion != null && direccion.isNotEmpty)
          body['direccion'] = direccion;

        return _callBackend(
          'PUT',
          '/clientes/$id',
          params: {'id_tenant': tenant},
          body: body,
        );
      },
    ),

    ToolDefinition(
      name: 'eliminar_cliente',
      description: 'Elimina un cliente por su ID',
      parameters: [
        ToolParam.integer('id', description: 'ID del cliente', required: true),
        ToolParam.integer(
          'id_tenant',
          description: 'ID de la empresa (por defecto $_tenant)',
        ),
      ],
      handler: (p) => _callBackend(
        'DELETE',
        '/clientes/${p.getRequiredInt('id')}',
        params: {'id_tenant': p.getInt('id_tenant') ?? _tenant},
      ),
    ),

    ToolDefinition(
      name: 'crear_producto',
      description:
          'Crea y registra un NUEVO producto que aún no existe en el catálogo. Usar con verbos: agregar, crear, registrar, nuevo.',
      parameters: [
        ToolParam.string(
          'nombre',
          description: 'Nombre del producto',
          required: true,
        ),
        ToolParam.number(
          'precio_compra',
          description: 'Precio de compra',
          required: true,
        ),
        ToolParam.number(
          'precio_venta',
          description: 'Precio de venta',
          required: true,
        ),
        ToolParam.integer('stock', description: 'Stock inicial (opcional)'),
        ToolParam.integer(
          'id_tenant',
          description: 'ID de la empresa (por defecto $_tenant)',
        ),
      ],
      handler: (p) => _callBackend(
        'POST',
        '/productos',
        body: {
          'id_tenant': p.getInt('id_tenant') ?? _tenant,
          'nombre': p.getRequiredString('nombre'),
          'precio_compra': p.getRequiredDouble('precio_compra'),
          'precio_venta': p.getRequiredDouble('precio_venta'),
          if (p.getInt('stock') != null) 'stock': p.getInt('stock'),
        },
      ),
    ),

    ToolDefinition(
      name: 'listar_productos',
      description: 'Lista todos los productos disponibles',
      parameters: [
        ToolParam.integer(
          'id_tenant',
          description: 'ID de la empresa (por defecto $_tenant)',
        ),
      ],
      handler: (p) => _callBackend(
        'GET',
        '/productos',
        params: {'id_tenant': p.getInt('id_tenant') ?? _tenant},
      ),
    ),

    ToolDefinition(
      name: 'actualizar_producto',
      description:
          'Modifica datos de un producto EXISTENTE. Requiere su ID. Usar solo con verbos: actualizar, modificar, cambiar, editar.',
      parameters: [
        ToolParam.integer('id', description: 'ID del producto', required: true),
        ToolParam.string('nombre', description: 'Nuevo nombre (opcional)'),
        ToolParam.number(
          'precio_compra',
          description: 'Nuevo precio de compra (opcional)',
        ),
        ToolParam.number(
          'precio_venta',
          description: 'Nuevo precio de venta (opcional)',
        ),
        ToolParam.integer('stock', description: 'Nuevo stock (opcional)'),
        ToolParam.integer(
          'id_tenant',
          description: 'ID de la empresa (por defecto $_tenant)',
        ),
      ],
      handler: (p) {
        final id = p.getRequiredInt('id');
        final tenant = p.getInt('id_tenant') ?? _tenant;
        final body = <String, dynamic>{'id_tenant': tenant};

        final nombre = p.getString('nombre');
        final precioCompra = p.getDouble('precio_compra');
        final precioVenta = p.getDouble('precio_venta');
        final stock = p.getInt('stock');

        if (nombre != null && nombre.isNotEmpty) body['nombre'] = nombre;
        if (precioCompra != null) body['precio_compra'] = precioCompra;
        if (precioVenta != null) body['precio_venta'] = precioVenta;
        if (stock != null) body['stock'] = stock;

        return _callBackend(
          'PUT',
          '/productos/$id',
          params: {'id_tenant': tenant},
          body: body,
        );
      },
    ),

    ToolDefinition(
      name: 'eliminar_producto',
      description: 'Elimina un producto por su ID',
      parameters: [
        ToolParam.integer('id', description: 'ID del producto', required: true),
        ToolParam.integer(
          'id_tenant',
          description: 'ID de la empresa (por defecto $_tenant)',
        ),
      ],
      handler: (p) => _callBackend(
        'DELETE',
        '/productos/${p.getRequiredInt('id')}',
        params: {'id_tenant': p.getInt('id_tenant') ?? _tenant},
      ),
    ),

    ToolDefinition(
      name: 'crear_venta',
      description: 'Registra una nueva venta',
      parameters: [
        ToolParam.integer(
          'id_cliente',
          description: 'ID del cliente',
          required: true,
        ),
        ToolParam.array(
          'detalles',
          description: 'Lista de productos en la venta',
          required: true,
          itemType: ToolParam.object(
            'detalle',
            properties: [
              ToolParam.integer('id_producto', required: true),
              ToolParam.integer('cantidad', required: true),
              ToolParam.number('precio', required: true),
              ToolParam.number('subtotal'),
            ],
          ),
        ),
        ToolParam.integer(
          'id_tenant',
          description: 'ID de la empresa (por defecto $_tenant)',
        ),
      ],
      handler: (p) {
        final detalles = p.getRequiredList<Map<String, dynamic>>('detalles');
        return _callBackend(
          'POST',
          '/ventas',
          body: {
            'id_tenant': p.getInt('id_tenant') ?? _tenant,
            'id_cliente': p.getRequiredInt('id_cliente'),
            'estado': 'pendiente',
            'detalles': detalles,
          },
        );
      },
    ),

    ToolDefinition(
      name: 'listar_ventas',
      description: 'Lista todas las ventas registradas',
      parameters: [
        ToolParam.integer(
          'id_tenant',
          description: 'ID de la empresa (por defecto $_tenant)',
        ),
      ],
      handler: (p) => _callBackend(
        'GET',
        '/ventas',
        params: {'id_tenant': p.getInt('id_tenant') ?? _tenant},
      ),
    ),

    ToolDefinition(
      name: 'actualizar_estado_venta',
      description:
          'Cambia el estado de una venta (pendiente, completada, cancelada)',
      parameters: [
        ToolParam.integer('id', description: 'ID de la venta', required: true),
        ToolParam.enumType(
          'estado',
          values: ['pendiente', 'completada', 'cancelada'],
          description: 'Nuevo estado',
          required: true,
        ),
      ],
      handler: (p) => _callBackend(
        'PATCH',
        '/ventas/${p.getRequiredInt('id')}/estado',
        body: {'estado': p.getRequiredString('estado')},
      ),
    ),

    ToolDefinition(
      name: 'crear_compra',
      description: 'Registra una compra a proveedor',
      parameters: [
        ToolParam.string(
          'proveedor',
          description: 'Nombre del proveedor',
          required: true,
        ),
        ToolParam.array(
          'detalles',
          description: 'Lista de productos comprados',
          required: true,
          itemType: ToolParam.object(
            'detalle',
            properties: [
              ToolParam.integer('id_producto', required: true),
              ToolParam.integer('cantidad', required: true),
              ToolParam.number('precio', required: true),
              ToolParam.number('subtotal'),
            ],
          ),
        ),
        ToolParam.integer(
          'id_tenant',
          description: 'ID de la empresa (por defecto $_tenant)',
        ),
      ],
      handler: (p) {
        final detalles = p.getRequiredList<Map<String, dynamic>>('detalles');
        return _callBackend(
          'POST',
          '/compras',
          body: {
            'id_tenant': p.getInt('id_tenant') ?? _tenant,
            'proveedor': p.getRequiredString('proveedor'),
            'estado': 'pendiente',
            'detalles': detalles,
          },
        );
      },
    ),

    ToolDefinition(
      name: 'listar_compras',
      description: 'Lista todas las compras registradas',
      parameters: [
        ToolParam.integer(
          'id_tenant',
          description: 'ID de la empresa (por defecto $_tenant)',
        ),
      ],
      handler: (p) => _callBackend(
        'GET',
        '/compras',
        params: {'id_tenant': p.getInt('id_tenant') ?? _tenant},
      ),
    ),

    ToolDefinition(
      name: 'registrar_inventario',
      description: 'Registra un movimiento de inventario (entrada o salida)',
      parameters: [
        ToolParam.integer(
          'id_producto',
          description: 'ID del producto',
          required: true,
        ),
        ToolParam.enumType(
          'tipo',
          values: ['entrada', 'salida'],
          description: 'Tipo de movimiento',
          required: true,
        ),
        ToolParam.integer(
          'cantidad',
          description: 'Cantidad de unidades',
          required: true,
        ),
        ToolParam.string(
          'referencia',
          description: 'Referencia del movimiento (opcional)',
        ),
        ToolParam.integer(
          'id_tenant',
          description: 'ID de la empresa (por defecto $_tenant)',
        ),
      ],
      handler: (p) => _callBackend(
        'POST',
        '/inventario',
        body: {
          'id_tenant': p.getInt('id_tenant') ?? _tenant,
          'id_producto': p.getRequiredInt('id_producto'),
          'tipo': p.getRequiredString('tipo'),
          'cantidad': p.getRequiredInt('cantidad'),
          if (p.getString('referencia') != null)
            'referencia': p.getString('referencia'),
        },
      ),
    ),

    ToolDefinition(
      name: 'listar_inventario',
      description: 'Consulta el inventario actual',
      parameters: [
        ToolParam.integer(
          'id_tenant',
          description: 'ID de la empresa (por defecto $_tenant)',
        ),
      ],
      handler: (p) => _callBackend(
        'GET',
        '/inventario',
        params: {'id_tenant': p.getInt('id_tenant') ?? _tenant},
      ),
    ),

    ToolDefinition(
      name: 'crear_tenant',
      description: 'Registra una nueva empresa en el sistema',
      parameters: [
        ToolParam.string(
          'nombre_empresa',
          description: 'Nombre de la empresa',
          required: true,
        ),
        ToolParam.string(
          'email',
          description: 'Email de la empresa (opcional)',
        ),
        ToolParam.string(
          'telefono',
          description: 'Teléfono de la empresa (opcional)',
        ),
      ],
      handler: (p) => _callBackend(
        'POST',
        '/tenants',
        body: {
          'nombre_empresa': p.getRequiredString('nombre_empresa'),
          if (p.getString('email') != null) 'email': p.getString('email'),
          if (p.getString('telefono') != null)
            'telefono': p.getString('telefono'),
        },
      ),
    ),

    ToolDefinition(
      name: 'listar_tenants',
      description: 'Lista todas las empresas registradas',
      parameters: [],
      handler: (_) => _callBackend('GET', '/tenants'),
    ),
  ];

  // ── Ciclo de vida del modelo ─────────────────────────────────────────────

  @override
  void initState() {
    super.initState();
    _engine = LlamaEngine(LlamaBackend());
    _session = ChatSession(_engine);
    rootBundle.loadString('assets/prompt.txt').then((v) {
      _systemPrompt = v;
      _session.systemPrompt = v;
    });
  }

  @override
  void dispose() {
    _engine.dispose();
    _scrollController.dispose();
    _audioRecorder?.dispose();
    super.dispose();
  }

  Future<void> _inicializar() async {
    setState(() {
      _cargando = true;
      _estado = 'Verificando modelo...';
    });
    try {
      final dir = await getApplicationDocumentsDirectory();
      final modelPath = '${dir.path}/modelo.gguf';

      if (!File(modelPath).existsSync()) {
        setState(() => _estado = 'Descargando modelo (~2GB)...');
        final url =
            'https://huggingface.co/Qwen/Qwen2.5-3B-Instruct-GGUF/resolve/main/qwen2.5-3b-instruct-q4_k_m.gguf';
        final request = http.Request('GET', Uri.parse(url));
        request.headers['Authorization'] = 'Bearer $_hfToken';
        final response = await http.Client().send(request);
        await response.stream.pipe(File(modelPath).openWrite());
      }

      setState(() => _estado = 'Cargando modelo en memoria...');
      _modelPath = modelPath;
      await _engine.loadModel(modelPath);
      _session = ChatSession(_engine, systemPrompt: _systemPrompt);

      setState(() => _estado = 'Descargando modelo de voz (~142MB)...');
      await _whisperCtrl.downloadModel(WhisperModel.base);

      setState(() {
        _modeloCargado = true;
        _whisperListo = true;
        _estado = '✅ Listo!';
        _cargando = false;
      });
    } catch (e) {
      setState(() {
        _estado = 'Error: $e';
        _cargando = false;
      });
    }
  }

  Future<void> _toggleRecording() async {
    if (_grabando) {
      final path = await _audioRecorder?.stop();
      setState(() {
        _grabando = false;
        _estado = 'Transcribiendo...';
        _cargando = true;
      });
      try {
        if (path != null) {
          final result = await _whisperCtrl.transcribe(
            model: WhisperModel.base,
            audioPath: path,
            lang: 'es',
          );
          final text = (result?.transcription.text ?? '').trim();
          setState(() {
            if (text.isNotEmpty) _controller.text = text;
            _estado = '✅ Listo!';
            _cargando = false;
          });
        }
      } catch (e) {
        setState(() {
          _estado = 'Error al transcribir: $e';
          _cargando = false;
        });
      }
    } else {
      final status = await Permission.microphone.request();
      if (!status.isGranted) {
        setState(() => _estado = 'Permiso de micrófono denegado');
        return;
      }
      _audioRecorder ??= AudioRecorder();
      final dir = await getTemporaryDirectory();
      final audioPath = '${dir.path}/audio_temp.wav';
      await _audioRecorder!.start(
        const RecordConfig(
          encoder: AudioEncoder.wav,
          sampleRate: 16000,
          numChannels: 1,
        ),
        path: audioPath,
      );
      setState(() {
        _grabando = true;
        _estado = '🎙 Grabando... (toca para detener)';
      });
    }
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollController.hasClients) {
        _scrollController.animateTo(
          _scrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOut,
        );
      }
    });
  }

  // ── Loop ReAct ───────────────────────────────────────────────────────────

  String _resumirParaModelo(String toolName, Map<String, dynamic> result) {
    final statusCode = result['statusCode'] as int?;
    if (statusCode != null && statusCode >= 300) {
      return 'Error $statusCode: ${result['body']}';
    }
    if (result['error'] != null) return 'Error: ${result['error']}';

    final body = result['body'];
    final data = body is Map ? body['data'] : null;

    switch (toolName) {
      case 'listar_clientes':
        final count = data is List ? data.length : '?';
        return 'Se encontraron $count clientes.';
      case 'listar_productos':
        final count = data is List ? data.length : '?';
        return 'Se encontraron $count productos.';
      case 'listar_tenants':
        final count = data is List ? data.length : '?';
        return 'Se encontraron $count empresas.';
      case 'listar_ventas':
        final count = data is List ? data.length : '?';
        return 'Se encontraron $count ventas.';
      case 'listar_compras':
        final count = data is List ? data.length : '?';
        return 'Se encontraron $count compras.';
      case 'listar_inventario':
        final count = data is List ? data.length : '?';
        return 'Se encontraron $count movimientos.';
      case 'crear_cliente':
        final id = data is Map ? data['id_cliente'] : null;
        return 'Cliente creado con id_cliente=$id.';
      case 'crear_producto':
        final id = data is Map ? data['id_producto'] : null;
        return 'Producto creado con id_producto=$id.';
      case 'crear_venta':
        final id = data is Map ? data['id_venta'] : null;
        return 'Venta creada con id_venta=$id.';
      case 'crear_compra':
        final id = data is Map ? data['id_compra'] : null;
        return 'Compra creada con id_compra=$id.';
      case 'crear_tenant':
        final id = data is Map ? data['id_tenant'] : null;
        return 'Empresa creada con id_tenant=$id.';
      default:
        return 'Operación completada exitosamente.';
    }
  }

  String _buildSynthesisMessage(String originalRequest) {
    final lines = <String>[];

    for (int i = 0; i < _steps.length; i++) {
      final step = _steps[i];
      if (step.type != 'tool_call') continue;
      if (i + 1 >= _steps.length || _steps[i + 1].type != 'tool_result') {
        continue;
      }

      final result = _steps[i + 1];
      final statusCode = result.data['statusCode'] as int?;
      if (statusCode == null || statusCode >= 300) continue;

      final tool = step.data['tool'] as String;
      final params = step.data['params'] as Map<String, dynamic>;
      final body = result.data['body'];
      final data = body is Map ? body['data'] : null;

      switch (tool) {
        case 'crear_cliente':
          final id = data is Map ? data['id_cliente'] : null;
          lines.add(
            '- Cliente "${params['nombre']} ${params['apellido']}" creado con id_cliente=$id',
          );
        case 'crear_producto':
          final id = data is Map ? data['id_producto'] : null;
          lines.add(
            '- Producto "${params['nombre']}" creado con id_producto=$id',
          );
        case 'crear_venta':
          final id = data is Map ? data['id_venta'] : null;
          lines.add('- Venta creada con id_venta=$id');
        case 'crear_compra':
          final id = data is Map ? data['id_compra'] : null;
          lines.add('- Compra creada con id_compra=$id');
        case 'crear_tenant':
          final id = data is Map ? data['id_tenant'] : null;
          lines.add(
            '- Empresa "${params['nombre_empresa']}" creada con id_tenant=$id',
          );
        default:
          break;
      }
    }

    if (lines.isEmpty) return '';

    return [
      'Resumen de lo ejecutado hasta ahora:',
      ...lines,
      '',
      'Solicitud original: "$originalRequest"',
      'IMPORTANTE: Usa EXACTAMENTE los ids indicados arriba (id_cliente, id_producto, id_venta, id_compra, id_tenant). No uses otros ids.',
    ].join('\n');
  }

  Future<void> _runAgent() async {
    if (!_modeloCargado) return;
    final userText = _controller.text.trim();
    if (userText.isEmpty) return;

    setState(() {
      _cargando = true;
      _steps.clear();
      _chat.add(ChatEntry(isUser: true, text: userText));
      _controller.clear();
    });
    _scrollToBottom();

    final tools = _tools;

    try {
      await _session
          .create(
            [LlamaTextContent(userText)],
            tools: tools,
            parallelToolCalls: true,
          )
          .drain();

      for (int i = 0; i < 10; i++) {
        final lastMsg = _session.history.last;
        final toolCalls = lastMsg.parts
            .whereType<LlamaToolCallContent>()
            .toList();

        debugPrint(
          '[Agente] Iteración $i — '
          'partes en respuesta: ${lastMsg.parts.map((p) => p.runtimeType).toList()} — '
          'tool calls: ${toolCalls.map((t) => t.name).toList()}',
        );

        if (toolCalls.isEmpty) {
          final text = lastMsg.content.trim();
          debugPrint('[Agente] Sin tool calls → finaliza. Texto: "$text"');
          setState(
            () => _steps.add(
              AgentStep('finish', {
                'message': text.isEmpty ? 'Solicitud completada.' : text,
              }),
            ),
          );
          break;
        }

        for (final tc in toolCalls) {
          debugPrint(
            '[Agente] Ejecutando tool: ${tc.name} con params: ${tc.arguments}',
          );

          setState(
            () => _steps.add(
              AgentStep('tool_call', {'tool': tc.name, 'params': tc.arguments}),
            ),
          );

          Map<String, dynamic> result;
          try {
            final tool = tools.firstWhere((t) => t.name == tc.name);
            final rawResult = await tool.invoke(tc.arguments);
            result = rawResult is Map<String, dynamic>
                ? rawResult
                : {'result': rawResult};
          } catch (e) {
            result = {'error': e.toString()};
          }

          debugPrint(
            '[Agente] Resultado de ${tc.name}: statusCode=${result['statusCode']}',
          );

          setState(() => _steps.add(AgentStep('tool_result', result)));

          _session.addMessage(
            LlamaChatMessage.withContent(
              role: LlamaChatRole.tool,
              content: [
                LlamaToolResultContent(
                  name: tc.name,
                  result: _resumirParaModelo(tc.name, result),
                  id: tc.id,
                ),
              ],
            ),
          );
        }

        debugPrint('[Agente] Llamando al modelo para siguiente turno...');
        final synthesis = _buildSynthesisMessage(userText);
        if (synthesis.isNotEmpty) {
          debugPrint('[Agente] Síntesis inyectada:\n$synthesis');
        }
        await _session
            .create(
              synthesis.isNotEmpty ? [LlamaTextContent(synthesis)] : [],
              tools: tools,
              parallelToolCalls: true,
            )
            .drain();
      }
    } catch (e) {
      setState(() => _steps.add(AgentStep('error', {'message': 'Error: $e'})));
    }

    final finishStep = _steps.where((s) => s.type == 'finish').lastOrNull;
    final agentText =
        finishStep?.data['message'] as String? ?? 'Solicitud completada.';

    setState(() {
      _chat.add(
        ChatEntry(isUser: false, text: agentText, steps: List.from(_steps)),
      );
      _cargando = false;
    });
    _scrollToBottom();
  }

  // ── UI helpers ───────────────────────────────────────────────────────────

  List<TextSpan> _tokenizeJson(String text) {
    const keyColor = Color(0xFF82AAFF);
    const stringColor = Color(0xFFC3E88D);
    const numberColor = Color(0xFFF78C6C);
    const boolNullColor = Color(0xFFFFCB6B);
    const punctColor = Color(0xFFBBBBBB);

    final spans = <TextSpan>[];
    final re = RegExp(
      r'("(?:[^"\\]|\\.)*")\s*:|'
      r'("(?:[^"\\]|\\.)*")|'
      r'(-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)|'
      r'(true|false|null)|'
      r'([{}\[\],:])',
    );
    int last = 0;
    for (final m in re.allMatches(text)) {
      if (m.start > last) {
        spans.add(
          TextSpan(
            text: text.substring(last, m.start),
            style: const TextStyle(color: punctColor),
          ),
        );
      }
      if (m.group(1) != null) {
        spans.add(
          TextSpan(
            text: '${m.group(1)}:',
            style: const TextStyle(color: keyColor),
          ),
        );
      } else if (m.group(2) != null) {
        spans.add(
          TextSpan(
            text: m.group(2),
            style: const TextStyle(color: stringColor),
          ),
        );
      } else if (m.group(3) != null) {
        spans.add(
          TextSpan(
            text: m.group(3),
            style: const TextStyle(color: numberColor),
          ),
        );
      } else if (m.group(4) != null) {
        spans.add(
          TextSpan(
            text: m.group(4),
            style: const TextStyle(color: boolNullColor),
          ),
        );
      } else {
        spans.add(
          TextSpan(
            text: m.group(5),
            style: const TextStyle(color: punctColor),
          ),
        );
      }
      last = m.end;
    }
    if (last < text.length) {
      spans.add(
        TextSpan(
          text: text.substring(last),
          style: const TextStyle(color: punctColor),
        ),
      );
    }
    return spans;
  }

  Widget _buildStepCard(AgentStep step) {
    switch (step.type) {
      case 'tool_call':
        final params = step.data['params'] as Map<String, dynamic>;
        final paramsRaw = const JsonEncoder.withIndent('  ').convert(params);
        return _buildCard(
          icon: Icons.build_circle_outlined,
          iconColor: const Color(0xFF89B4FA),
          title: '🔧  ${step.data['tool']}',
          headerColor: const Color(0xFF313244),
          body: params.isEmpty
              ? const Text(
                  'sin parámetros',
                  style: TextStyle(color: Color(0xFF6C7086), fontSize: 12),
                )
              : SelectableText.rich(
                  TextSpan(
                    children: _tokenizeJson(paramsRaw),
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12,
                      height: 1.6,
                    ),
                  ),
                ),
        );

      case 'tool_result':
        final ok =
            step.data['statusCode'] != null &&
            (step.data['statusCode'] as int) < 300;
        final hasError = step.data['error'] != null;
        final bodyRaw = const JsonEncoder.withIndent('  ').convert(
          step.data.containsKey('body') ? step.data['body'] : step.data,
        );
        return _buildCard(
          icon: (!hasError && ok)
              ? Icons.check_circle_outline
              : Icons.error_outline,
          iconColor: (!hasError && ok) ? Colors.green[400]! : Colors.red[400]!,
          title: 'Resultado del backend',
          badge:
              step.data['statusCode']?.toString() ??
              (hasError ? 'Error' : 'OK'),
          headerColor: (!hasError && ok)
              ? const Color(0xFF313244)
              : Colors.red.shade900.withValues(alpha: 0.5),
          body: SelectableText.rich(
            TextSpan(
              children: _tokenizeJson(bodyRaw),
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 12,
                height: 1.6,
              ),
            ),
          ),
        );

      case 'finish':
        return _buildCard(
          icon: Icons.auto_awesome,
          iconColor: Colors.amber[400]!,
          title: 'Agente finalizado',
          headerColor: Colors.amber.shade900.withValues(alpha: 0.4),
          body: Text(
            step.data['message'] as String,
            style: const TextStyle(color: Color(0xFFCDD6F4), fontSize: 13),
          ),
        );

      default:
        return _buildCard(
          icon: Icons.warning_amber_rounded,
          iconColor: Colors.red[400]!,
          title: 'Error',
          headerColor: Colors.red.shade900.withValues(alpha: 0.5),
          body: Text(
            step.data['message'] as String? ?? step.data.toString(),
            style: TextStyle(
              color: Colors.red[300],
              fontFamily: 'monospace',
              fontSize: 12,
            ),
          ),
        );
    }
  }

  Widget _buildCard({
    required IconData icon,
    required Color iconColor,
    required String title,
    required Color headerColor,
    required Widget body,
    String? badge,
  }) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        color: const Color(0xFF1E1E2E),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFF313244)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            decoration: BoxDecoration(
              color: headerColor,
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(9),
              ),
            ),
            child: Row(
              children: [
                Icon(icon, size: 15, color: iconColor),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    title,
                    style: const TextStyle(
                      color: Color(0xFFCDD6F4),
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (badge != null)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFF45475A),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(
                      badge,
                      style: const TextStyle(
                        color: Color(0xFFA6ADC8),
                        fontSize: 10,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          Padding(padding: const EdgeInsets.all(12), child: body),
        ],
      ),
    );
  }

  Widget _buildChatBubble(ChatEntry entry) {
    if (entry.isUser) {
      return Align(
        alignment: Alignment.centerRight,
        child: Container(
          margin: const EdgeInsets.only(bottom: 12, left: 56),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: const Color(0xFF89B4FA),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Text(
            entry.text,
            style: const TextStyle(color: Color(0xFF1E1E2E), fontSize: 13),
          ),
        ),
      );
    }

    final toolCount = entry.steps.where((s) => s.type == 'tool_call').length;

    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.only(bottom: 12, right: 56),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: const Color(0xFF1E1E2E),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: const Color(0xFF313244)),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Padding(
                    padding: EdgeInsets.only(top: 1),
                    child: Icon(
                      Icons.smart_toy_outlined,
                      color: Color(0xFF89B4FA),
                      size: 14,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      entry.text,
                      style: const TextStyle(
                        color: Color(0xFFCDD6F4),
                        fontSize: 13,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (entry.steps.isNotEmpty)
              Theme(
                data: Theme.of(
                  context,
                ).copyWith(dividerColor: Colors.transparent),
                child: ExpansionTile(
                  tilePadding: const EdgeInsets.symmetric(horizontal: 4),
                  title: Text(
                    '$toolCount ${toolCount == 1 ? 'acción ejecutada' : 'acciones ejecutadas'}',
                    style: const TextStyle(
                      color: Color(0xFF6C7086),
                      fontSize: 11,
                    ),
                  ),
                  iconColor: const Color(0xFF6C7086),
                  collapsedIconColor: const Color(0xFF6C7086),
                  children: entry.steps.map(_buildStepCard).toList(),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildTypingIndicator() {
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          color: const Color(0xFF1E1E2E),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: const Color(0xFF313244)),
        ),
        child: const Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.smart_toy_outlined, color: Color(0xFF89B4FA), size: 14),
            SizedBox(width: 8),
            SizedBox(
              width: 12,
              height: 12,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: Color(0xFF89B4FA),
              ),
            ),
            SizedBox(width: 8),
            Text(
              'Procesando...',
              style: TextStyle(color: Color(0xFF6C7086), fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildChatArea() {
    if (_chat.isEmpty) {
      return const Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.smart_toy_outlined, color: Color(0xFF45475A), size: 36),
            SizedBox(height: 8),
            Text(
              'Escribe algo para comenzar',
              style: TextStyle(color: Color(0xFF45475A), fontSize: 13),
            ),
          ],
        ),
      );
    }
    return ListView.builder(
      controller: _scrollController,
      itemCount: _chat.length + (_cargando ? 1 : 0),
      itemBuilder: (_, i) {
        if (i == _chat.length) return _buildTypingIndicator();
        return _buildChatBubble(_chat[i]);
      },
    );
  }

  // ── Build ────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final statusColor = _estado.startsWith('✅')
        ? Colors.green[400]
        : _estado.startsWith('Error') || _estado.startsWith('❌')
        ? Colors.red[400]
        : Colors.blue[300];

    return Scaffold(
      backgroundColor: const Color(0xFF181825),
      appBar: AppBar(
        backgroundColor: const Color(0xFF1E1E2E),
        elevation: 0,
        title: const Row(
          children: [
            Icon(Icons.smart_toy_outlined, color: Color(0xFF89B4FA), size: 20),
            SizedBox(width: 8),
            Text(
              'Agente de Ventas',
              style: TextStyle(
                color: Color(0xFFCDD6F4),
                fontSize: 16,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
        actions: [
          if (_chat.isNotEmpty)
            IconButton(
              icon: const Icon(
                Icons.delete_outline,
                color: Color(0xFF6C7086),
                size: 20,
              ),
              tooltip: 'Limpiar chat',
              onPressed: _cargando
                  ? null
                  : () => setState(() {
                      _chat.clear();
                      _session.reset();
                    }),
            ),
        ],
      ),
      body: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Status bar
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: const Color(0xFF1E1E2E),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: const Color(0xFF313244)),
              ),
              child: Row(
                children: [
                  if (_cargando)
                    const SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  else
                    Icon(Icons.circle, size: 10, color: statusColor),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _estado,
                      style: TextStyle(
                        color: statusColor,
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  if (!_modeloCargado)
                    TextButton.icon(
                      onPressed: _cargando ? null : _inicializar,
                      icon: const Icon(Icons.download_rounded, size: 14),
                      label: const Text(
                        'Inicializar',
                        style: TextStyle(fontSize: 12),
                      ),
                      style: TextButton.styleFrom(
                        foregroundColor: const Color(0xFF89B4FA),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 4,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 12),

            // Chat area
            Expanded(child: _buildChatArea()),
            const SizedBox(height: 8),

            // Ejemplos chips
            SizedBox(
              height: 32,
              child: ListView.builder(
                scrollDirection: Axis.horizontal,
                itemCount: _ejemplos.length,
                itemBuilder: (context, index) => Padding(
                  padding: const EdgeInsets.only(right: 6.0),
                  child: ActionChip(
                    label: Text(
                      'Ejemplo ${index + 1}',
                      style: const TextStyle(
                        fontSize: 11,
                        color: Color(0xFFA6ADC8),
                      ),
                    ),
                    backgroundColor: const Color(0xFF313244),
                    side: const BorderSide(color: Color(0xFF45475A)),
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    visualDensity: VisualDensity.compact,
                    onPressed: () =>
                        setState(() => _controller.text = _ejemplos[index]),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 8),

            // Input row
            Row(
              children: [
                SizedBox(
                  width: 44,
                  height: 44,
                  child: ElevatedButton(
                    onPressed: (!_whisperListo || (_cargando && !_grabando))
                        ? null
                        : _toggleRecording,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: _grabando
                          ? Colors.red[400]
                          : const Color(0xFF45475A),
                      disabledBackgroundColor: const Color(0xFF313244),
                      padding: EdgeInsets.zero,
                      shape: const CircleBorder(),
                    ),
                    child: Icon(
                      _grabando ? Icons.stop_rounded : Icons.mic_rounded,
                      size: 18,
                      color: _grabando ? Colors.white : const Color(0xFFA6ADC8),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: _controller,
                    style: const TextStyle(
                      color: Color(0xFFCDD6F4),
                      fontSize: 13,
                    ),
                    decoration: InputDecoration(
                      hintText: 'Escribe tu mensaje...',
                      hintStyle: const TextStyle(
                        color: Color(0xFF45475A),
                        fontSize: 13,
                      ),
                      filled: true,
                      fillColor: const Color(0xFF1E1E2E),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(24),
                        borderSide: const BorderSide(color: Color(0xFF313244)),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(24),
                        borderSide: const BorderSide(color: Color(0xFF89B4FA)),
                      ),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 10,
                      ),
                    ),
                    maxLines: 3,
                    minLines: 1,
                    onSubmitted: (_) {
                      if (!_cargando && _modeloCargado) _runAgent();
                    },
                  ),
                ),
                const SizedBox(width: 8),
                SizedBox(
                  width: 44,
                  height: 44,
                  child: ElevatedButton(
                    onPressed: (_cargando || !_modeloCargado)
                        ? null
                        : _runAgent,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF89B4FA),
                      disabledBackgroundColor: const Color(0xFF313244),
                      padding: EdgeInsets.zero,
                      shape: const CircleBorder(),
                    ),
                    child: _cargando
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          )
                        : const Icon(
                            Icons.send_rounded,
                            size: 18,
                            color: Color(0xFF1E1E2E),
                          ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
