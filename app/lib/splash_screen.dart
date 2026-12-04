import 'dart:async';

import 'package:flutter/material.dart';

import 'app/branding.dart';

/// Branded startup screen shown before the main shell.
///
/// It only handles presentation and timing: settings are loaded in `main`
/// before `runApp`, and [destination] is opaque so tests can supply a stand-in
/// instead of the full shell.
class SplashScreen extends StatefulWidget {
  final Widget destination;
  final Duration duration;

  const SplashScreen({
    super.key,
    required this.destination,
    this.duration = const Duration(milliseconds: 2500),
  });

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _fadeAnimation;
  Timer? _timer;

  @override
  void initState() {
    super.initState();

    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    );
    _fadeAnimation = CurvedAnimation(
      parent: _controller,
      curve: Curves.easeOut,
    );
    _controller.forward();

    _timer = Timer(widget.duration, _showDestination);
  }

  void _showDestination() {
    if (!mounted) return;

    Navigator.of(context).pushReplacement(
      PageRouteBuilder<void>(
        pageBuilder: (_, __, ___) => widget.destination,
        transitionDuration: const Duration(milliseconds: 500),
        transitionsBuilder: (_, animation, __, child) {
          return FadeTransition(opacity: animation, child: child);
        },
      ),
    );
  }

  @override
  void dispose() {
    _timer?.cancel();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF050817),
      body: FadeTransition(
        opacity: _fadeAnimation,
        child: SizedBox.expand(
          child: Image.asset(
            BrandingAssets.splash,
            fit: BoxFit.cover,
            alignment: Alignment.center,
            semanticLabel: 'Moonlight Studio',
          ),
        ),
      ),
    );
  }
}
