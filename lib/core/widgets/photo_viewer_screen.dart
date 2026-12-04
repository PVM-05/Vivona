import 'package:flutter/material.dart';
import 'package:photo_view/photo_view.dart';
import 'package:photo_view/photo_view_gallery.dart';
import 'app_storage_image.dart';

class PhotoViewerScreen extends StatelessWidget {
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
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        iconTheme: const IconThemeData(color: Colors.white),
      ),
      extendBodyBehindAppBar: true,
      body: FutureBuilder<List<String>>(
        future: AppStorageImage.resolveSignedUrlList(
          imageUrls,
          defaultBucket: defaultBucket,
        ),
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) {
            return const Center(
              child: CircularProgressIndicator(color: Colors.white),
            );
          }

          final resolvedUrls = snapshot.data ?? imageUrls;

          return PhotoViewGallery.builder(
            itemCount: resolvedUrls.length,
            builder: (context, index) {
              return PhotoViewGalleryPageOptions(
                imageProvider: ResizeImage.resizeIfNeeded(
                  2048,
                  null,
                  NetworkImage(resolvedUrls[index]),
                ),
                initialScale: PhotoViewComputedScale.contained,
                minScale: PhotoViewComputedScale.contained * 0.8,
                maxScale: PhotoViewComputedScale.covered * 3,
                heroAttributes: PhotoViewHeroAttributes(tag: resolvedUrls[index]),
              );
            },
            pageController: PageController(initialPage: initialIndex),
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
