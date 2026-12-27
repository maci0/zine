/**
 * Menu bars, menu buttons, and context menus with Windows keyboard behavior.
 *
 * A trigger has `aria-haspopup` followed by its `.win2k-menu`:
 *
 *     <li role="none">
 *       <button class="win2k-menubar-item" role="menuitem" aria-haspopup="menu" aria-expanded="false">File</button>
 *       <ul class="win2k-menu" role="menu">...</ul>
 *     </li>
 *
 * Choosing an item closes the menu, restores focus, toggles its check mark,
 * clicks the item (so plain click listeners work), and emits bubbling `win2k:select`.
 */
/** Focus target on menu close: none, menu title, or prior focus. */
export type Refocus = "stay" | "title" | "back";
export type Options = {
    signal?: AbortSignal;
};
export interface MenuEntry {
    /** `&` marks the access key, `&&` is an ampersand, and text after a tab is the shortcut. */
    label: string;
    /** Runs when the item is chosen. */
    action?: () => void;
    /** Present on items with a check mark. */
    checked?: boolean;
    /** The mark is a dot, and the items around it lose theirs. */
    radio?: boolean;
    /** URL of a 16 pixel image. */
    icon?: string;
    /** Makes the item a link. */
    href?: string;
    /** Bold: what a double click would do. */
    default?: boolean;
    disabled?: boolean;
    /** Hidden behind the personalized-menu chevron until expanded. */
    rare?: boolean;
    /** A submenu. */
    items?: MenuList;
}
export type MenuList = (MenuEntry | "-")[];
/** Runs a `.win2k-menubar`. */
export declare function menubar(bar: HTMLElement, { signal }?: Options): void;
/** Runs a button with a menu after it, such as Start. */
export declare function menuButton(button: HTMLElement, { signal }?: Options): void;
/**
 * Opens `menu` at the pointer on right-click or long-press, or at the focused
 * element on Menu key / Shift+F10. Reparents the menu to the end of `body` or
 * the target's enclosing dialog.
 */
export declare function contextMenu(targets: HTMLElement | HTMLElement[], menu: HTMLElement, { signal }?: Options): void;
/** Turns `"&New\tCtrl+N"` into an underlined access key and a shortcut. */
export declare function menuLabel(label: string): DocumentFragment;
/** Builds a `.win2k-menu` from data. */
export declare function createMenu(entries: MenuList): HTMLUListElement;
