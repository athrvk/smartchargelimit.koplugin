local _ = require("gettext")
return {
    name = "smartchargelimit",
    version = "0.1.0",
    fullname = _("Smart charge limit"),
    description = _([[Keeps the battery between 40 % and 80 % on a charger (USB or Qi), so it doesn't sit full all day. Charging always goes back on when KOReader sleeps or exits.]]),
}
