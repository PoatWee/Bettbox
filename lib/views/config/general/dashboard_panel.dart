part of '../general.dart';

Future<void> openDashboardPanel(WidgetRef ref) async {
  var (port, secret) = ref.read(
    patchClashConfigProvider.select(
      (state) => (state.externalControllerPort, state.secret ?? ''),
    ),
  );
  // v15: profile 写了 external-controller/secret 时核心以 profile 为准
  // （patch.go），面板地址必须用同一份，否则端口/secret 错位连不上后端。
  try {
    final profile = globalState.config.currentProfile;
    if (profile != null) {
      final content = await File(
        await appPath.getProfilePath(profile.id),
      ).readAsString();
      final yaml = loadYaml(content);
      if (yaml is Map) {
        final controller = yaml['external-controller']?.toString().trim();
        if (controller != null && controller.isNotEmpty) {
          final parsedPort = int.tryParse(controller.split(':').last);
          if (parsedPort != null) port = parsedPort;
          final profileSecret = yaml['secret']?.toString() ?? '';
          if (profileSecret.isNotEmpty) secret = profileSecret;
        }
      }
    }
  } catch (_) {}
  final (panel, https) = ref.read(
    appSettingProvider.select(
      (state) => (state.dashboardPanel, state.dashboardPanelHttps),
    ),
  );
  final query = <String, String>{
    'hostname': '127.0.0.1',
    'port': '$port',
    if (secret.isNotEmpty) 'secret': secret,
  };
  final scheme = https ? 'https' : 'http';
  final uri = switch (panel) {
    DashboardPanel.zashboard =>
      secret.isEmpty
          ? Uri.parse('http://127.0.0.1:$port/ui/')
          : Uri.parse(
              'http://127.0.0.1:$port/ui/#/setup?${Uri(queryParameters: query).query}',
            ),
    DashboardPanel.metacubexd => Uri.parse(
      '$scheme://d.metacubex.one/#/setup?${Uri(queryParameters: {...query, 'http': '1'}).query}',
    ),
    DashboardPanel.yacd => Uri(
      scheme: scheme,
      host: 'yacd.metacubex.one',
      path: '/',
      queryParameters: {...query, 'hostname': 'http://127.0.0.1'},
    ),
  };
  if (await canLaunchUrl(uri)) {
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }
}

String _dashboardPanelName(DashboardPanel panel) =>
    panel == DashboardPanel.zashboard
    ? '${panel.label} (${appLocalizations.builtIn})'
    : panel.label;

void _showDashboardPanelSheet(BuildContext context) {
  showSheet(
    context: context,
    props: const SheetProps(expandable: false),
    builder: (_, type) => AdaptiveSheetScaffold(
      type: type,
      title: appLocalizations.dashboardPanel,
      body: const _DashboardPanelSheet(),
    ),
  );
}

class _DashboardPanelSheet extends ConsumerWidget {
  const _DashboardPanelSheet();

  @override
  Widget build(BuildContext context, ref) {
    final (panel, https) = ref.watch(
      appSettingProvider.select(
        (state) => (state.dashboardPanel, state.dashboardPanelHttps),
      ),
    );

    return generateListView(shrinkWrap: true, [
      ...generateSection(
        items: [
          for (final item in DashboardPanel.values)
            ListItem.radio(
              title: Text(_dashboardPanelName(item)),
              delegate: RadioDelegate<DashboardPanel>(
                value: item,
                groupValue: panel,
                onChanged: (value) {
                  if (value == null) {
                    return;
                  }
                  ref
                      .read(appSettingProvider.notifier)
                      .updateState(
                        (state) => state.copyWith(dashboardPanel: value),
                      );
                },
              ),
            ),
        ],
      ),
      if (panel != DashboardPanel.zashboard)
        ...generateSection(
          items: [
            ListItem.switchItem(
              leading: const AppIcon(Icons.lock_outline),
              title: Text(appLocalizations.useHttpsLink),
              subtitle: Text(appLocalizations.dashboardPanelHttpsDesc),
              delegate: SwitchDelegate(
                value: https,
                onChanged: (value) {
                  ref
                      .read(appSettingProvider.notifier)
                      .updateState(
                        (state) => state.copyWith(dashboardPanelHttps: value),
                      );
                },
              ),
            ),
          ],
        ),
    ]);
  }
}
