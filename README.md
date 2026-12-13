# LCJBShim + TweakSettings Demo (SideStore + LiveContainer)

Demo chứng minh khả năng chạy **TweakSettings**, **PreferenceLoader**, và chuyển hướng **Application Support / NSUserDefaults** ngay trên setup **SideStore + LiveContainer** hiện tại mà không cần sửa hay build lại LiveContainer gốc.

## Thành phần trong repo
- `LCJBShim/`: Tạo `LCJBShim.dylib` dùng Objective-C method swizzling + `fishhook` (tương thích hoàn toàn chế độ **JITLess**, không cần `MSHookFunction` C-level):
  - Redirect `CFPrefsPlistSource` cho các domain tweak về `Tweaks/SharedContainer/Library/Preferences/` để `TweakSettings` và các Guest App dùng chung cấu hình.
  - Redirect `/Library/Application Support/...`, `/Library/PreferenceLoader/...`, `/Library/PreferenceBundles/...` (kể cả prefix `/var/jb/...` của rootless) về `Tweaks/RootFS/Library/...`.
  - Chặn nút Respring/UICache trong `TweakSettings` bằng thông báo an toàn thay vì gọi `/bin/sh`.
- `DemoTweak/`: Tweak mẫu (`DemoTweak.dylib`) kèm `DemoTweakPrefs.bundle` (thuần plist, đăng ký controller động nên không cần codesign riêng `.bundle` trên JITLess) và `config.json` đặt trong `Application Support`.
- `.github/workflows/build.yml`: Workflow tự động build `LCJBShim.dylib`, `DemoTweak.dylib`, cây `RootFS` mẫu và `TweakSettings.ipa` trên `macos-latest`.

## Cách sử dụng
1. Tạo một repo GitHub mới, đẩy toàn bộ mã nguồn này lên nhánh `main` (hoặc chạy tay ở tab **Actions**).
2. Tải artifact `lc-tweaksettings-demo` về iPhone.
3. Giải nén `LCJBShim-Tweaks-Package.zip`, chép toàn bộ nội dung trong `Tweaks/` (`LCJBShim.dylib`, `DemoTweak.dylib`, thư mục `RootFS`) vào thư mục **Tweaks** của LiveContainer (qua ứng dụng **Files** -> `LiveContainer/Tweaks` hoặc trong app LiveContainer).
4. Mở tab **Tweaks** trong LiveContainer, bấm nút **Sign** (biểu tượng chữ ký) nếu bạn dùng chế độ JITLess.
5. Cài `TweakSettings.ipa` vào LiveContainer như một Guest App bình thường.
6. Mở `TweakSettings` trong LiveContainer -> chọn **DemoTweak** -> thay đổi chữ hoặc tắt/bật switch.
7. Mở một app bất kỳ khác trong LiveContainer -> bạn sẽ thấy popup `DemoTweak Active` hiển thị đúng nội dung vừa chỉnh trong `TweakSettings` và trạng thái đọc thành công file từ `Application Support`.
