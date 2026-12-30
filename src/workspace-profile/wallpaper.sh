# ---------------------------------------------------------------------------
# Default XFCE wallpaper: without xfdesktop the X root is a flat colour, which
# is what made the desktop look like it had no background image.
# ---------------------------------------------------------------------------
# Name every parent: install -d only applies ownership to named leaves.
install -d -m 0755 -o dev -g dev /home/dev/.config 2>/dev/null || true
install -d -m 0700 -o dev -g dev /home/dev/.config/xfce4 /home/dev/.config/xfce4/xfconf /home/dev/.config/xfce4/xfconf/xfce-perchannel-xml 2>/dev/null || true
chown dev:dev /home/dev/.config /home/dev/.config/xfce4 /home/dev/.config/xfce4/xfconf /home/dev/.config/xfce4/xfconf/xfce-perchannel-xml 2>/dev/null || true
if [ ! -f /home/dev/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-desktop.xml ]; then
  #@embed workspace/config/xfce4-desktop.xml /home/dev/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-desktop.xml
  chown dev:dev /home/dev/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-desktop.xml 2>/dev/null || true
fi
