# ---------------------------------------------------------------------------
# Default XFCE wallpaper: without xfdesktop the X root is a flat colour, which
# is what made the desktop look like it had no background image.
# ---------------------------------------------------------------------------
install -d -m 0700 -o dev -g dev /home/dev/.config/xfce4/xfconf/xfce-perchannel-xml 2>/dev/null || true
if [ ! -f /home/dev/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-desktop.xml ]; then
  cat > /home/dev/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-desktop.xml <<'N8CODE_DESKTOP_XML'
<?xml version="1.0" encoding="UTF-8"?>

<channel name="xfce4-desktop" version="1.0">
  <property name="backdrop" type="empty">
    <property name="screen0" type="empty">
      <property name="monitorVNC-0" type="empty">
        <property name="workspace0" type="empty">
          <property name="color-style" type="int" value="0"/>
          <property name="image-style" type="int" value="5"/>
          <property name="last-image" type="string" value="/usr/share/backgrounds/xfce/xfce-shapes.svg"/>
        </property>
        <property name="workspace1" type="empty">
          <property name="color-style" type="int" value="0"/>
          <property name="image-style" type="int" value="5"/>
          <property name="last-image" type="string" value="/usr/share/backgrounds/xfce/xfce-shapes.svg"/>
        </property>
        <property name="workspace2" type="empty">
          <property name="color-style" type="int" value="0"/>
          <property name="image-style" type="int" value="5"/>
          <property name="last-image" type="string" value="/usr/share/backgrounds/xfce/xfce-shapes.svg"/>
        </property>
        <property name="workspace3" type="empty">
          <property name="color-style" type="int" value="0"/>
          <property name="image-style" type="int" value="5"/>
          <property name="last-image" type="string" value="/usr/share/backgrounds/xfce/xfce-shapes.svg"/>
        </property>
      </property>
    </property>
  </property>
</channel>
N8CODE_DESKTOP_XML
  chown dev:dev /home/dev/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-desktop.xml 2>/dev/null || true
fi
