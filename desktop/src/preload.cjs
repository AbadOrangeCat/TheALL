const { contextBridge, ipcRenderer } = require('electron');
const methods = new Set([
  'cli.status', 'cli.check', 'cli.install', 'update.status', 'update.check', 'update.install', 'app.info', 'clipboard.writeText', 'mobile.exportCertificate', 'settings.get', 'connection.save', 'connection.remove', 'models.list',
  'folder.select', 'chat.update', 'workspace.rename', 'workspace.delete',
  'mobile.enable', 'mobile.disable', 'mobile.pair', 'mobile.devices', 'mobile.revoke',
  'draft.get', 'draft.save', 'workspace.create', 'workspace.select', 'workspace.reorder',
  'chat.seen', 'tab.create', 'tab.select', 'tab.rename', 'tab.close', 'tab.reorder', 'pane.split', 'pane.close', 'pane.resize',
  'update.highlights', 'update.highlightsShown', 'settings.save', 'mobile.relay.status', 'mobile.relay.configure', 'mobile.info', 'mobile.certificate', 'workspace.metadata'
]);
contextBridge.exposeInMainWorld('theall', Object.freeze({
  invoke(method, payload = {}) {
    if (!methods.has(method)) return Promise.reject(new Error('Unsupported desktop operation'));
    return ipcRenderer.invoke('theall:desktop', method, payload);
  }
}));
