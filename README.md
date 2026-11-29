# NixOS-Tux-Interactive3DWallpaper
Interactive (composable 4 in 1) NixOS Wallpaper I promptgrammed to enhance my KDE Plasma Desktop.

## [Try it out by clicking here](https://richardscharf.github.io/NixOS-Tux-Interactive3DWallpaper/nixos_tux_interactive_3d_wallpaper.html)

### Usage
- you can interact with it using mouse movements, clicks and the scroll wheel.
- you can also toggle the different wallpapers / overlays at the top (pinned HUD)
- settings gives you more granular control over the different styles, pins and bindings

<img width="3840" height="2160" alt="Screenshot" src="https://github.com/user-attachments/assets/8a6058ec-98d1-4d67-970f-f35a19572095" />


## Plugin Features:
- Interact with your wallpaper using your mouse and scroll wheel
- Battery sensitive pause/resume logic settings
  <img width="1029" height="887" alt="image" src="https://github.com/user-attachments/assets/e7ee408c-a38c-418f-94d4-72b821c47321" />


## default interactive wallpaper.html features:
Toggle-able *4 in 1* Wallpapers with configurable settings
<img width="2519" height="1720" alt="image" src="https://github.com/user-attachments/assets/cf3c458b-a075-4057-b050-ab43decd1677" />






Default Interactions:
- Main Logo:
  - click
    - Glitch effect on tux logo
    - pulse-wave glow effect
  - scroll wheel
      - adjusts mouse hover glow radius 
- Math Backdrop:
  - click
      - pulse-wave glow effect
   - Scroll wheel
      - adjusts mouse hover glow radius
- Calisthenics
  - mouse proximity driven rep speed
  - click
    - transition (into/from handstand/back-lever)
  - Scroll-wheel
    - adjusts mouse hover glow radius
- Snow:
  - scroll-wheel
    - adjusts force field (push) radius

## How to install:
If you're on Nix OS you can just place it in the same folder as your main configuration.nix file (usually /etc/nixos) and then import it like this:

_(place this line inside configuration.nix file:)_

``imports = [
./wallpaperPlugin.nix
];``

then run `sudo nixos-rebuild switch`, reboot into the new configuration and then you can go into the Wallpaper Settings of KDE Plasma (by right clicking on an empty space on your desktop and selecting "Desktop and Wallpaper", or pressing Ctrl+Shift+D) and then you should see and select the Wallpaper type: ``NixOS WebGL Wallpaper``

There you can paste the path to the nixos_tux_interactive_3d_wallpaper.html file. For example:


file:///home/YOURUSERNAME/Downloads/nixos_tux_interactive_3d_wallpaper.html
