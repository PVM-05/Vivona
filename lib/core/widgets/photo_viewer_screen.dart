import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:photo_view/photo_view.dart';
import 'package:photo_view/photo_view_gallery.dart';
import 'app_storage_image.dart';

class PhotoViewerScreen extends StatefulWidget {
  final List<String> imageUrls;
  final int initialIndex;
  final String defaultBucket;

  const PhotoViewerScreen({
    super.key,
    required this.imageUrls,
    this.initialIndex = 0,
    this.defaultBucket = 'issue-images',
  });

  @override
  State<PhotoViewerScreen> createState() => _PhotoViewerScreenState();
}

class _PhotoViewerScreenState extends State<PhotoViewerScreen> {
  late final PageController _pageController;
  late Future<List<String>> _resolvedFuture;

  @override
  void initState() {
    super.initState();
    _pageController = PageController(initialPage: widget.initialIndex);
    _resolvedFuture = AppStorageImage.resolveSignedUrlList(
      widget.imageUrls,
      defaultBucket: widget.defaultBucket,
    );
  }

  @override
  void didUpdateWidget(covariant PhotoViewerScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.imageUrls != widget.imageUrls ||
        oldWidget.defaultBucket != widget.defaultBucket) {
      _resolvedFuture = AppStorageImage.resolveSignedUrlList(
        widget.imageUrls,
        defaultBucket: widget.defaultBucket,
      );
    }
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isWidgetTest =
        WidgetsBinding.instance.runtimeType.toString().contains('Test');

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        iconTheme: const IconThemeData(color: Colors.white),
      ),
      extendBodyBehindAppBar: true,
      body: FutureBuilder<List<String>>(
        future: _resolvedFuture,
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) {
            return const Center(
              child: CircularProgressIndicator(color: Colors.white),
            );
          }

          final resolvedUrls = snapshot.data ?? widget.imageUrls;

          return PhotoViewGallery.builder(
            itemCount: resolvedUrls.length,
            builder: (context, index) {
              final resolvedUrl = resolvedUrls[index];
              if (resolvedUrl.isEmpty) {
                return PhotoViewGalleryPageOptions.customChild(
                  child: const Center(
                    child: Icon(
                      Icons.broken_image_outlined,
                      color: Colors.white54,
                      size: 48,
                    ),
                  ),
                  heroAttributes: PhotoViewHeroAttributes(
                    tag: 'photo_error_$index',
                  ),
                );
              }
              final raw = index < widget.imageUrls.length
                  ? widget.imageUrls[index]
                  : resolvedUrl;
              final target = AppStorageImage.parseStorageTarget(
                raw,
                defaultBucket: widget.defaultBucket,
              );
              final ImageProvider<Object> baseProvider = isWidgetTest
                  ? NetworkImage(resolvedUrl)
                  : CachedNetworkImageProvider(
                      resolvedUrl,
                      cacheKey: target?.cacheKey ?? resolvedUrl,
                    );

              return PhotoViewGalleryPageOptions(
                imageProvider: ResizeImage.resizeIfNeeded(
                  2048,
                  null,
                  baseProvider,
                ),
                initialScale: PhotoViewComputedScale.contained,
                minScale: PhotoViewComputedScale.contained * 0.8,
                maxScale: PhotoViewComputedScale.covered * 3,
                heroAttributes: PhotoViewHeroAttributes(tag: '$resolvedUrl#$index'),
              );
            },
            pageController: _pageController,
            scrollPhysics: const BouncingScrollPhysics(),
            backgroundDecoration: const BoxDecoration(color: Colors.black),
            loadingBuilder: (context, event) => const Center(
              child: CircularProgressIndicator(color: Colors.white),
            ),
          );
        },
      ),
    );
  }
}
