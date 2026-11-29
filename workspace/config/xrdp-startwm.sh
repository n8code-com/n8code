#!/bin/sh
# xrdp session startup for N8code
if [ -r /etc/profile ]; then
  . /etc/profile
fi
unset SESSION_MANAGER
unset DBUS_SESSION_BUS_ADDRESS
exec startxfce4
