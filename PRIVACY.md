# Privacy Policy for TextureScanner

*Last updated: December 2026*

TextureScanner is designed to run **100% on your device**. We do not collect, transmit, sell, or share any personal data.

## Data Processing
- **Camera & Depth Sensors**: Photos and LiDAR / Dual-Wide depth frames captured inside the app are processed locally on your iPhone to synthesize PBR texture maps and `.blend` files. Nothing is uploaded to any external server by the app.
- **Photo Library**: Photos you explicitly import through the iOS Photos Picker are read locally to extract color and embedded depth data.
- **Motion Sensors**: Device orientation data (`CoreMotion`) is used transiently in memory to display the parallel-surface alignment guide and is never recorded or transmitted.
- **Local & User-Initiated Export**: Saved materials are stored locally in your device's Files container (`On My iPhone › TextureScanner › PBRTextures`). If you choose to export or enable Auto-Sync to a folder in iCloud Drive, an SMB network share, or share a ZIP via the iOS Share Sheet (e.g., to OneDrive, Proton Drive, or Google Drive), those transfers are initiated solely by you and governed by the respective service's privacy policy.

## Analytics & Tracking
TextureScanner contains **no** third-party SDKs, **no** analytics, **no** crash trackers, and **no** advertising frameworks.

## Contact
For privacy questions or support, please open an issue at https://github.com/LiMuBei/iOS-PBRTextureScanner/issues.
