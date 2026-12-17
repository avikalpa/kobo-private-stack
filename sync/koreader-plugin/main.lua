local Device = require("device")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")

local Bridge = WidgetContainer:extend{ name = "kpsreadingbridge", is_doc_only = false }
function Bridge:kick()
    if Device:isKobo() then
        os.execute('/bin/sh /mnt/onboard/.adds/kobo-reading-sync/bridge.sh </dev/null >/dev/null 2>&1 &')
        UIManager:scheduleIn(150, self.kick, self)
    end
end
function Bridge:init() UIManager:scheduleIn(15, self.kick, self) end
function Bridge:onNetworkConnected()
    UIManager:unschedule(self.kick)
    UIManager:scheduleIn(3, self.kick, self)
end
function Bridge:onCloseWidget() UIManager:unschedule(self.kick) end
return Bridge
