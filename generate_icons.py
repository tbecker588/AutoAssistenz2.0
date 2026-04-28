from PIL import Image
import json
import os

# Pfade
icon_dir = "/Users/thomasbecker/Desktop/Xcode Projekte/Auto Assistent 2.0/Auto Assistent 2.0/Assets.xcassets/AppIcon.appiconset"
original_path = os.path.join(icon_dir, "copy_8D6568EB-AB8E-4D59-A966-DB02094F6767.JPEG")

# Original-Bild laden
img = Image.open(original_path).convert("RGBA")

# Icon-Größen für iPhone und iPad definieren
sizes = [
    # iPhone
    (20, "iphone", "20x20@1x"),
    (40, "iphone", "20x20@2x"),
    (60, "iphone", "20x20@3x"),
    (29, "iphone", "29x29@1x"),
    (58, "iphone", "29x29@2x"),
    (87, "iphone", "29x29@3x"),
    (40, "iphone", "40x40@1x"),
    (80, "iphone", "40x40@2x"),
    (120, "iphone", "40x40@3x"),
    (57, "iphone", "57x57@1x"),
    (114, "iphone", "57x57@2x"),
    (60, "iphone", "60x60@1x"),
    (120, "iphone", "60x60@2x"),
    (180, "iphone", "60x60@3x"),
    # iPad
    (20, "ipad", "20x20@1x"),
    (40, "ipad", "20x20@2x"),
    (29, "ipad", "29x29@1x"),
    (58, "ipad", "29x29@2x"),
    (40, "ipad", "40x40@1x"),
    (80, "ipad", "40x40@2x"),
    (50, "ipad", "50x50@1x"),
    (100, "ipad", "50x50@2x"),
    (72, "ipad", "72x72@1x"),
    (144, "ipad", "72x72@2x"),
    (76, "ipad", "76x76@1x"),
    (152, "ipad", "76x76@2x"),
    (167, "ipad", "83.5x83.5@2x"),
    # App Store
    (1024, "ios-marketing", "1024x1024@1x"),
]

images_data = []

for size, idiom, filename_hint in sizes:
    # Create resized image
    resized = img.resize((size, size), Image.Resampling.LANCZOS)
    
    # Filename generieren
    filename = f"AppIcon-{size}x{size}.png"
    filepath = os.path.join(icon_dir, filename)
    resized.save(filepath, "PNG")
    
    # Eintrag für Contents.json erstellen
    entry = {
        "filename": filename,
        "idiom": idiom,
        "scale": "1x",
        "size": f"{size}x{size}"
    }
    
    images_data.append(entry)
    print(f"✓ Erstellt: {filename} ({size}x{size})")

# Contents.json generieren
contents = {
    "images": images_data,
    "info": {
        "author": "xcode",
        "version": 1
    }
}

with open(os.path.join(icon_dir, "Contents.json"), "w") as f:
    json.dump(contents, f, indent=2)

print("\n✓ Contents.json aktualisiert")
print(f"✓ Total: {len(images_data)} Icons generiert")
