import json
import os

icon_dir = "/Users/thomasbecker/Desktop/Xcode Projekte/Auto Assistent 2.0/Auto Assistent 2.0/Assets.xcassets/AppIcon.appiconset"

# Definiere alle erforderlichen Icon-Größen für iPhone und iPad
icons = [
    # iPhone
    {"size": "20x20", "idiom": "iphone", "scale": "2x", "filename": "AppIcon-40x40.png"},
    {"size": "20x20", "idiom": "iphone", "scale": "3x", "filename": "AppIcon-60x60.png"},
    {"size": "29x29", "idiom": "iphone", "scale": "2x", "filename": "AppIcon-58x58.png"},
    {"size": "29x29", "idiom": "iphone", "scale": "3x", "filename": "AppIcon-87x87.png"},
    {"size": "40x40", "idiom": "iphone", "scale": "2x", "filename": "AppIcon-80x80.png"},
    {"size": "40x40", "idiom": "iphone", "scale": "3x", "filename": "AppIcon-120x120.png"},
    {"size": "60x60", "idiom": "iphone", "scale": "2x", "filename": "AppIcon-120x120.png"},
    {"size": "60x60", "idiom": "iphone", "scale": "3x", "filename": "AppIcon-180x180.png"},
    
    # iPad
    {"size": "20x20", "idiom": "ipad", "scale": "1x", "filename": "AppIcon-20x20.png"},
    {"size": "20x20", "idiom": "ipad", "scale": "2x", "filename": "AppIcon-40x40.png"},
    {"size": "29x29", "idiom": "ipad", "scale": "1x", "filename": "AppIcon-29x29.png"},
    {"size": "29x29", "idiom": "ipad", "scale": "2x", "filename": "AppIcon-58x58.png"},
    {"size": "40x40", "idiom": "ipad", "scale": "1x", "filename": "AppIcon-40x40.png"},
    {"size": "40x40", "idiom": "ipad", "scale": "2x", "filename": "AppIcon-80x80.png"},
    {"size": "76x76", "idiom": "ipad", "scale": "1x", "filename": "AppIcon-76x76.png"},
    {"size": "76x76", "idiom": "ipad", "scale": "2x", "filename": "AppIcon-152x152.png"},
    {"size": "83.5x83.5", "idiom": "ipad", "scale": "2x", "filename": "AppIcon-167x167.png"},
    
    # App Store
    {"size": "1024x1024", "idiom": "ios-marketing", "scale": "1x", "filename": "AppIcon-1024x1024.png"},
]

contents = {
    "images": icons,
    "info": {
        "author": "xcode",
        "version": 1
    }
}

with open(os.path.join(icon_dir, "Contents.json"), "w") as f:
    json.dump(contents, f, indent=2)

print("✓ Contents.json korrigiert mit allen erforderlichen Icon-Größen")
