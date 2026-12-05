import 'dart:io' show Platform;

import 'package:material_ui/material_ui.dart';

import 'src/rubiks_cube_bindings.g.dart';

void main() {
  runApp(const RubiksCubeApp());
}

/// Metal 側のクリアカラー（RubiksCubeRenderer.clearColor）と一致させる背景色。
const _background = Color(0xFF101418);

class RubiksCubeApp extends StatelessWidget {
  const RubiksCubeApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Metal Rubik\'s Cube',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.orange,
          brightness: Brightness.dark,
        ),
        scaffoldBackgroundColor: _background,
      ),
      home: const RubiksCubePage(),
    );
  }
}

class RubiksCubePage extends StatefulWidget {
  const RubiksCubePage({super.key});

  @override
  State<RubiksCubePage> createState() => _RubiksCubePageState();
}

class _RubiksCubePageState extends State<RubiksCubePage> {
  /// 画面上のキューブ表示サイズ（論理ピクセル）
  static const double _cubeViewSize = 320;

  /// FFIgen が生成した Swift クラス（@objc RubiksCubeBridge）の Dart ラッパー。
  /// メソッド呼び出しは objc_msgSend による同期呼び出しで、MethodChannel を経由しない。
  RubiksCubeBridge? _bridge;
  int? _textureId;
  String? _error;

  double _speed = 1.0;
  bool _paused = false;

  late final AppLifecycleListener _lifecycleListener;

  @override
  void initState() {
    super.initState();
    _lifecycleListener = AppLifecycleListener(
      // バックグラウンドでは描画ループを止め、復帰時はユーザーの一時停止状態に戻す
      onHide: () => _bridge?.pause(),
      onShow: () {
        if (!_paused) _bridge?.resume();
      },
    );

    if (!Platform.isIOS) {
      _error = 'このサンプルは iOS（Metal）専用です。';
      return;
    }
    // devicePixelRatio を得るため最初のフレーム後にテクスチャを作成する
    WidgetsBinding.instance.addPostFrameCallback((_) => _createTexture());
  }

  void _createTexture() {
    if (!mounted) return;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final pixels = (_cubeViewSize * dpr).round();

    try {
      // ① 初期化: Swift クラスを生成し、Metal レンダラ + FlutterTexture を同期的に作成
      final bridge = RubiksCubeBridge();
      final id = bridge.createTextureWithWidth(pixels, height: pixels);
      if (id < 0) {
        bridge.dispose();
        setState(() => _error = 'ネイティブテクスチャの作成に失敗しました。');
        return;
      }
      bridge.setRotationSpeed(_speed);
      setState(() {
        _bridge = bridge;
        _textureId = id;
      });
    } on Object catch (e) {
      // RubiksCubeBridge クラスが見つからない（Xcode ターゲット未登録など）場合
      setState(() => _error = 'ネイティブクラスの読み込みに失敗しました: $e');
    }
  }

  void _onSpeedChanged(double value) {
    debugPrint('[DIAG] onSpeedChanged $value');
    setState(() => _speed = value);
    // ② 回転速度変更: スライダー操作のたびに直接ネイティブへ反映（同期・ゼロ遅延）
    _bridge?.setRotationSpeed(value);
  }

  void _togglePause() {
    debugPrint('[DIAG] togglePause paused=$_paused');
    final bridge = _bridge;
    if (bridge == null) return;
    // ③ 一時停止 / 再開
    _paused ? bridge.resume() : bridge.pause();
    // ネイティブ側の状態をそのまま読み戻す（同期呼び出しなので即座に取得できる）
    setState(() => _paused = bridge.isPaused);
  }

  @override
  void dispose() {
    _lifecycleListener.dispose();
    // ④ 破棄: CADisplayLink 停止、テクスチャ登録解除、Metal リソース解放
    _bridge?.dispose();
    _bridge = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Metal × FFIgen Rubik\'s Cube'),
        backgroundColor: _background,
        centerTitle: true,
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: Center(
                child: SizedBox.square(
                  dimension: _cubeViewSize,
                  child: _buildCubeView(theme),
                ),
              ),
            ),
            _ControlPanel(
              speed: _speed,
              paused: _paused,
              enabled: _textureId != null,
              onSpeedChanged: _onSpeedChanged,
              onTogglePause: _togglePause,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCubeView(ThemeData theme) {
    if (_error case final error?) {
      return Center(
        child: Text(
          error,
          textAlign: TextAlign.center,
          style: theme.textTheme.bodyLarge?.copyWith(
            color: theme.colorScheme.error,
          ),
        ),
      );
    }
    if (_textureId case final id?) {
      // Metal の描画結果（CVPixelBuffer）を外部テクスチャとして表示
      return Texture(textureId: id, filterQuality: FilterQuality.medium);
    }
    return const Center(child: CircularProgressIndicator());
  }
}

class _ControlPanel extends StatelessWidget {
  const _ControlPanel({
    required this.speed,
    required this.paused,
    required this.enabled,
    required this.onSpeedChanged,
    required this.onTogglePause,
  });

  final double speed;
  final bool paused;
  final bool enabled;
  final ValueChanged<double> onSpeedChanged;
  final VoidCallback onTogglePause;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(24),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              const Icon(Icons.speed),
              const SizedBox(width: 8),
              Text('回転スピード', style: theme.textTheme.titleMedium),
              const Spacer(),
              Semantics(
                identifier: 'speed-value',
                child: Text(
                  '×${speed.toStringAsFixed(1)}',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ],
          ),
          Semantics(
            identifier: 'speed-slider',
            child: Slider(
              value: speed,
              min: 0,
              max: 5,
              divisions: 50,
              label: '×${speed.toStringAsFixed(1)}',
              onChanged: enabled ? onSpeedChanged : null,
            ),
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            child: MergeSemantics(
              child: Semantics(
                identifier: 'pause-button',
                child: FilledButton.icon(
                  onPressed: enabled ? onTogglePause : null,
                  icon: Icon(paused ? Icons.play_arrow : Icons.pause),
                  label: Text(paused ? '再開' : '一時停止'),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
