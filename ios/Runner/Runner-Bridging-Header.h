//
//  Runner-Bridging-Header.h
//
//  1. Xcode ビルド時（通常）:
//     Swift から Objective-C のシンボル（GeneratedPluginRegistrant）を参照するためのブリッジヘッダ。
//
//  2. FFIgen 解析時（`dart run ffigen`、-DFFIGEN_PARSE=1 が付与される）:
//     Swift の `@objc(RubiksCubeBridge)` クラスの Objective-C 宣言を読み込み、
//     Dart バインディング（lib/src/rubiks_cube_bindings.g.dart）を生成させる。
//     Flutter.framework のヘッダは FFIgen（libclang）から解決できないため、
//     解析時は GeneratedPluginRegistrant.h を読み込まない。
//

#ifdef FFIGEN_PARSE
#import "RubiksCubeBridgeFFI.h"
#else
#import "GeneratedPluginRegistrant.h"
#endif
