import 'package:flutter/material.dart';

import 'detection_screen.dart';
import 'models_screen.dart';
import 'projects_screen.dart';
import 'settings_screen.dart';

/// Root navigation shell — bottom nav across the four primary areas.
class AppShell extends StatefulWidget {
  const AppShell({super.key});

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  int _index = 0;
  final _detectKey = GlobalKey<DetectionScreenState>();
  final _modelsKey = GlobalKey<ModelsScreenState>();

  static const _destinations = [
    NavigationDestination(
      icon: Icon(Icons.folder_outlined),
      selectedIcon: Icon(Icons.folder),
      label: 'Projects',
    ),
    NavigationDestination(
      icon: Icon(Icons.camera_alt_outlined),
      selectedIcon: Icon(Icons.camera_alt),
      label: 'Detect',
    ),
    NavigationDestination(
      icon: Icon(Icons.dataset_outlined),
      selectedIcon: Icon(Icons.dataset),
      label: 'Models',
    ),
    NavigationDestination(
      icon: Icon(Icons.settings_outlined),
      selectedIcon: Icon(Icons.settings),
      label: 'Settings',
    ),
  ];

  void _selectTab(int i) {
    final leavingDetect = _index == 1 && i != 1;
    ScaffoldMessenger.of(context).clearSnackBars();
    setState(() => _index = i);

    if (i == 1) {
      _detectKey.currentState?.resumeDetection();
    } else if (leavingDetect) {
      _detectKey.currentState?.pauseDetection();
    }

    if (i == 2) {
      _modelsKey.currentState?.refreshModels();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: IndexedStack(
        index: _index,
        children: [
          const ProjectsScreen(),
          DetectionScreen(
            key: _detectKey,
            onOpenModelsTab: () => _selectTab(2),
          ),
          ModelsScreen(key: _modelsKey),
          const SettingsScreen(),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _index,
        destinations: _destinations,
        onDestinationSelected: _selectTab,
      ),
    );
  }
}
