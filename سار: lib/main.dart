import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:llama_flutter_android/llama_flutter_android.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const QwenChatApp());
}

class ChatItem {
  final String role;
  String content;

  ChatItem({
    required this.role,
    required this.content,
  });

  Map<String, dynamic> toJson() {
    return {
      'role': role,
      'content': content,
    };
  }

  factory ChatItem.fromJson(Map<String, dynamic> json) {
    return ChatItem(
      role: json['role'] as String,
      content: json['content'] as String,
    );
  }
}

class QwenChatApp extends StatelessWidget {
  const QwenChatApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Qwen Chat',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.teal,
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
      ),
      home: const ChatPage(),
    );
  }
}

class ChatPage extends StatefulWidget {
  const ChatPage({super.key});

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  final LlamaController _controller = LlamaController();
  final TextEditingController _textController = TextEditingController();
  final ScrollController _scrollController = ScrollController();

  final List<ChatItem> _messages = [];

  bool _modelLoaded = false;
  bool _loadingModel = false;
  bool _generating = false;

  String? _modelName;
  String _status = 'اختر نموذج GGUF للبدء';

  static const String _historyKey = 'qwen_chat_history';

  @override
  void initState() {
    super.initState();
    unawaited(_loadHistory());
  }

  Future<void> _loadHistory() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(_historyKey);

      if (saved == null) return;

      final decoded = jsonDecode(saved) as List<dynamic>;

      if (!mounted) return;

      setState(() {
        _messages
          ..clear()
          ..addAll(
            decoded.map(
              (item) => ChatItem.fromJson(
                Map<String, dynamic>.from(item as Map),
              ),
            ),
          );
      });

      _scrollToBottom();
    } catch (e) {
      debugPrint('History loading error: $e');
    }
  }

  Future<void> _saveHistory() async {
    try {
      final prefs = await SharedPreferences.getInstance();

      final data = _messages
          .map((message) => message.toJson())
          .toList();

      await prefs.setString(
        _historyKey,
        jsonEncode(data),
      );
    } catch (e) {
      debugPrint('History saving error: $e');
    }
  }

  Future<void> _pickAndLoadModel() async {
    if (_loadingModel || _generating) return;

    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['gguf'],
        allowMultiple: false,
      );

      if (result == null || result.files.isEmpty) return;

      final file = result.files.first;
      final path = file.path;

      if (path == null) {
        _showMessage('تعذر الوصول إلى ملف النموذج');
        return;
      }

      setState(() {
        _loadingModel = true;
        _status = 'جارٍ تحميل النموذج...';
      });

      final gpu = await _controller.detectGpu();

      await _controller.loadModel(
        modelPath: path,
        threads: 4,
        contextSize: 2048,
        gpuLayers: gpu.recommendedGpuLayers,
      );

      if (!mounted) return;

      setState(() {
        _modelLoaded = true;
        _loadingModel = false;
        _modelName = file.name;
        _status = 'النموذج جاهز للدردشة';
      });

      _showMessage('تم تحميل النموذج بنجاح');
    } catch (e) {
      if (!mounted) return;

      setState(() {
        _loadingModel = false;
        _modelLoaded = false;
        _status = 'تعذر تحميل النموذج';
      });

      _showMessage('خطأ في تحميل النموذج: $e');
    }
  }

  Future<void> _sendMessage() async {
    final text = _textController.text.trim();

    if (text.isEmpty || _generating) return;

    if (!_modelLoaded) {
      _showMessage('اختر نموذج GGUF أولاً');
      return;
    }

    _textController.clear();

    setState(() {
      _messages.add(
        ChatItem(role: 'user', content: text),
      );

      _messages.add(
        ChatItem(role: 'assistant', content: ''),
      );

      _generating = true;
      _status = 'يفكر الآن...';
    });

    _scrollToBottom();

    try {
      final loaded = await _controller.isModelLoaded();

      if (!loaded) {
        throw Exception('النموذج غير محمّل');
      }

      // نرسل آخر 20 رسالة لتقليل استهلاك الذاكرة والسياق.
      final recentMessages = _messages.length > 20
          ? _messages.sublist(_messages.length - 20)
          : _messages;

      final promptMessages = recentMessages
          .where((message) => message.content.isNotEmpty)
          .map(
            (message) => ChatMessage(
              role: message.role,
              content: message.content,
            ),
          )
          .toList();

      await for (final token in _controller.generateChat(
        messages: promptMessages,
        template: 'chatml',
        temperature: 0.7,
        maxTokens: 512,
      )) {
        if (!mounted) return;

        setState(() {
          _messages.last.content += token;
        });

        _scrollToBottom();
      }

      await _saveHistory();
    } catch (e) {
      if (mounted) {
        setState(() {
          if (_messages.isNotEmpty &&
              _messages.last.role == 'assistant' &&
              _messages.last.content.isEmpty) {
            _messages.last.content = 'حدث خطأ أثناء توليد الرد: $e';
          }
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _generating = false;
          _status = _modelLoaded
              ? 'النموذج جاهز للدردشة'
              : 'اختر نموذج GGUF للبدء';
        });

        await _saveHistory();
      }
    }
  }

  Future<void> _stopGeneration() async {
    try {
      await _controller.stop();
    } catch (e) {
      debugPrint('Stop error: $e');
    }
  }

  Future<void> _clearChat() async {
    if (_generating) {
      _showMessage('أوقف التوليد أولاً');
      return;
    }

    setState(() {
      _messages.clear();
    });

    await _saveHistory();

    try {
      await _controller.clearContext();
    } catch (e) {
      debugPrint('Clear context error: $e');
    }
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scrollController.hasClients) return;

      _scrollController.animateTo(
        _scrollController.position.maxScrollExtent,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOut,
      );
    });
  }

  void _showMessage(String message) {
    if (!mounted) return;

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  @override
  void dispose() {
    _textController.dispose();
    _scrollController.dispose();
    unawaited(_controller.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Qwen Chat'),
        actions: [
          IconButton(
            tooltip: 'اختيار نموذج',
            onPressed: _loadingModel || _generating
                ? null
                : _pickAndLoadModel,
            icon: const Icon(Icons.folder_open),
          ),
          IconButton(
            tooltip: 'مسح المحادثة',
            onPressed: _clearChat,
            icon: const Icon(Icons.delete_outline),
          ),
        ],
      ),
      body: Column(
        children: [
          _buildStatus(),
          Expanded(
            child: _messages.isEmpty
                ? _buildWelcome()
                : _buildMessageList(),
          ),
          _buildInputArea(),
        ],
      ),
    );
  }

  Widget _buildStatus() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: Row(
        children: [
          Icon(
            _modelLoaded ? Icons.check_circle : Icons.info_outline,
            color: _modelLoaded ? Colors.green : Colors.orange,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _modelName == null
                  ? _status
                  : '$_status: $_modelName',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (_loadingModel)
            const SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
        ],
      ),
    );
  }

  Widget _buildWelcome() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              Icons.smart_toy_outlined,
              size: 64,
            ),
            const SizedBox(height: 16),
            const Text(
              'مرحباً بك في Qwen Chat',
              style: TextStyle(
                fontSize: 22,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 8),
            const Text(
              'حمّل نموذج GGUF من هاتفك وابدأ المحادثة محلياً.',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 20),
            FilledButton.icon(
              onPressed: _loadingModel || _generating
                  ? null
                  : _pickAndLoadModel,
              icon: const Icon(Icons.folder_open),
              label: const Text('اختيار نموذج GGUF'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMessageList() {
    return ListView.builder(
      controller: _scrollController,
      padding: const EdgeInsets.all(12),
      itemCount: _messages.length,
      itemBuilder: (context, index) {
        final message = _messages[index];
        final isUser = message.role == 'user';

        return Align(
          alignment: isUser
              ? Alignment.centerRight
              : Alignment.centerLeft,
          child: Container(
            constraints: BoxConstraints(
              maxWidth: MediaQuery.of(context).size.width * 0.85,
            ),
            margin: const EdgeInsets.symmetric(vertical: 6),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: isUser
                  ? Theme.of(context).colorScheme.primaryContainer
                  : Theme.of(context).colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(16),
            ),
            child: SelectableText(
              message.content.isEmpty && _generating && !isUser
                  ? '...'
                  : message.content,
              style: TextStyle(
                color: isUser
                    ? Theme.of(context).colorScheme.onPrimaryContainer
                    : Theme.of(context).colorScheme.onSurface,
                fontSize: 16,
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildInputArea() {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(
              child: TextField(
                controller: _textController,
                enabled: !_generating && !_loadingModel,
                minLines: 1,
                maxLines: 5,
                textInputAction: TextInputAction.newline,
                decoration: InputDecoration(
                  hintText: 'اكتب رسالتك...',
                  filled: true,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(24),
                  ),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 18,
                    vertical: 12,
                  ),
                ),
                onSubmitted: (_) => _sendMessage(),
              ),
            ),
            const SizedBox(width: 8),
            IconButton.filled(
              onPressed: _generating
                  ? _stopGeneration
                  : _sendMessage,
              icon: Icon(
                _generating ? Icons.stop : Icons.send,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
