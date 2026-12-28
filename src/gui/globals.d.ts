declare const van: {
  tags: Record<string, (...args: any[]) => any>;
  add(dom: Element, ...children: any[]): Element;
  state<T>(val: T): { val: T };
};
declare var win2k: Record<string, any> | undefined;
interface Window {
  __zineAppReady?: boolean;
  __zineDialogsReady?: boolean;
  __zineDialogsLoaded?: (() => void) | null;
  __zineExtrasReady?: boolean;
  __zineExtrasLoaded?: (() => void) | null;
  _fileDialogUpdate?: ((...args: any[]) => void) | null;
  ZineUI?: any;
  webkitAudioContext?: typeof AudioContext;
}
