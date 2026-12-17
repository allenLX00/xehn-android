import 'app_strings.dart';

// Fixed messages only. Never interpolate core exceptions, addresses or config.
// English fallback for locales other than the three Chinese catalogs.
String? psiphonConnectionFailure(AppStrings strings, String? code) {
  final message = _psiphonFailures[code];
  if (message == null) return null;
  return switch (strings.catalogId) {
    'zh_CN' => message.$2,
    'zh_HK' || 'zh_TW' => message.$3,
    _ => message.$1,
  };
}

const _psiphonFailures = <String, (String, String, String)>{
  'PSIPHON_CONFIG_MISSING': (
    'Psiphon configuration is missing or unreadable. Check the installed build.',
    'Psiphon 配置缺失或无法读取，请检查安装包。',
    'Psiphon 設定缺失或無法讀取，請檢查安裝套件。',
  ),
  'PSIPHON_CONFIG_INVALID': (
    'Psiphon configuration or region is invalid.',
    'Psiphon 配置或出口地区无效。',
    'Psiphon 設定或出口地區無效。',
  ),
  'PSIPHON_DATA_ROOT_FAILED': (
    'Psiphon could not prepare its private data directory. Check storage and retry.',
    'Psiphon 无法初始化私有数据目录，请检查存储空间后重试。',
    'Psiphon 無法初始化私人資料目錄，請檢查儲存空間後重試。',
  ),
  'PSIPHON_LIBRARY_FAILED': (
    'Psiphon tunnel library could not be loaded or initialized.',
    'Psiphon 隧道库加载或初始化失败。',
    'Psiphon 通道程式庫載入或初始化失敗。',
  ),
  'PSIPHON_START_FAILED': (
    'Psiphon tunnel startup failed. Retry or check the installed build.',
    'Psiphon 隧道启动失败，请重试或检查安装包。',
    'Psiphon 通道啟動失敗，請重試或檢查安裝套件。',
  ),
  'PSIPHON_SOCKS_FAILED': (
    'Psiphon could not allocate or bind its local SOCKS port.',
    'Psiphon 本地 SOCKS 端口分配或绑定失败。',
    'Psiphon 本機 SOCKS 連接埠分配或繫結失敗。',
  ),
  'PSIPHON_SOCKS_TIMEOUT': (
    'Psiphon local SOCKS proxy did not become ready in time.',
    'Psiphon 本地 SOCKS 代理启动超时。',
    'Psiphon 本機 SOCKS 代理啟動逾時。',
  ),
  'PSIPHON_TUNNEL_TIMEOUT': (
    'Psiphon tunnel connection timed out. Check network reachability and retry.',
    'Psiphon 远端隧道连接超时，请检查当前网络后重试。',
    'Psiphon 遠端通道連線逾時，請檢查目前網路後重試。',
  ),
  'PSIPHON_NETWORK_WAIT': (
    'Psiphon timed out while waiting for network connectivity.',
    'Psiphon 等待网络连接超时。',
    'Psiphon 等待網路連線逾時。',
  ),
  'PSIPHON_SOCKET_PROTECTION_FAILED': (
    'Psiphon did not connect; socket protection failed during startup.',
    'Psiphon 未连接成功，启动期间发生套接字保护失败。',
    'Psiphon 未連線成功，啟動期間發生通訊端保護失敗。',
  ),
  'PSIPHON_START_INTERRUPTED': (
    'Psiphon tunnel startup was interrupted.',
    'Psiphon 隧道启动被中断。',
    'Psiphon 通道啟動被中斷。',
  ),
};
