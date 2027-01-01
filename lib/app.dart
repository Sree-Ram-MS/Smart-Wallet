import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:home_widget/home_widget.dart';
import 'core/router/app_router.dart';
import 'core/theme/app_theme.dart';
import 'providers/providers.dart';
import 'services/agent_inbox_service.dart';
import 'services/cloud_sync_service.dart';
import 'widgets/cloud_sync_indicator.dart';
import 'widgets/add_transaction_sheet.dart';
import 'widgets/app_shell.dart';
import 'core/layout/responsive.dart';

class SmartWalletApp extends ConsumerStatefulWidget {
  const SmartWalletApp({super.key});

  @override
  ConsumerState<SmartWalletApp> createState() => _SmartWalletAppState();
}

class _SmartWalletAppState extends ConsumerState<SmartWalletApp> {
  @override
  void initState() {
    super.initState();
    CloudSyncService.instance
      ..prompter = AppCloudSyncPrompter()
      ..onDataReplaced = () {
        if (mounted) refreshAllData(ref);
      };
    _handleWidgetLaunch();
    // Import any signed agent records waiting in the Drive inbox.
    // Non-blocking and silent: no prompt, no-op when not connected.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(
        AgentInboxService.syncInBackground().then((result) {
          if (result != null && result.applied > 0 && mounted) {
            refreshAllData(ref);
          }
        }),
      );
    });
  }

  void _handleWidgetLaunch() {
    if (kIsWeb) return; // Home screen widgets are Android/iOS only.
    HomeWidget.initiallyLaunchedFromHomeWidget().then(_processUri);
    HomeWidget.widgetClicked.listen(_processUri);
  }

  void _processUri(Uri? uri) {
    if (uri == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final navCtx = rootNavigatorKey.currentContext;
      if (navCtx == null) return;

      if (uri.host == 'quick-add') {
        final type = uri.queryParameters['type'] ?? 'expense';
        final isSplit = type == 'split';
        showAppSheet(
          context: navCtx,
          isScrollControlled: true,
          builder: (_) => AddTransactionSheet(
            ref: ref,
            initialType: isSplit ? 'expense' : type,
            initialSplit: isSplit,
          ),
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final user = ref.watch(userProvider);
    final isDark = user?.isDarkMode ?? true;

    return MaterialApp.router(
      title: 'Smart Wallet',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light,
      darkTheme: AppTheme.dark,
      themeMode: isDark ? ThemeMode.dark : ThemeMode.light,
      routerConfig: appRouter,
      // Wide windows get a persistent sidebar; phones get the app unchanged.
      builder: (context, child) => AppShell(child: child ?? const SizedBox.shrink()),
    );
  }
}
