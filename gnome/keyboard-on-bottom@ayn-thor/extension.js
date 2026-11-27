import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';

export default class ThorBottomKeyboard extends Extension {
    enable() {
        const layout = Main.layoutManager;
        const index = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(layout), 'keyboardIndex');
        const monitorManager = global.backend.get_monitor_manager();

        this._previousIndexProperty = Object.getOwnPropertyDescriptor(layout, 'keyboardIndex');
        Object.defineProperty(layout, 'keyboardIndex', {
            configurable: true,
            get() {
                const bottom = monitorManager.get_monitor_for_connector('DSI-1');
                return layout.monitors[bottom] ? bottom : index.get.call(this);
            },
            set: index.set,
        });
        this._refreshKeyboard();
    }

    disable() {
        const layout = Main.layoutManager;

        if (this._previousIndexProperty)
            Object.defineProperty(layout, 'keyboardIndex', this._previousIndexProperty);
        else
            delete layout.keyboardIndex;

        this._previousIndexProperty = null;
        this._refreshKeyboard();
    }

    _refreshKeyboard() {
        const layout = Main.layoutManager;
        const monitor = layout.focusIndex;

        if (layout.monitors[monitor])
            layout.keyboardIndex = monitor;
    }
}
