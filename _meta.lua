local _ = require("gettext")
return {
    version = "0.2.0",
    fullname = _("Smart charge limit"),
    description = _([[Keeps the battery between 40 % and 80 % on a charger (USB or Qi), so it doesn't sit full all day. Charging always goes back on when KOReader exits, and after a crash or a reboot.]]),
}
