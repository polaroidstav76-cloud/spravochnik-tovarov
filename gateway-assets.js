/* Existing stored image URLs keep working through the same authenticated API route. */
(()=>{
 const old='https://tmxluzvymwldtxbaiekn.supabase.co/storage/',gateway='https://foto-26.ru/api/cloudshop/storage/';
 const rewrite=value=>{const prefix=[old,gateway].find(p=>typeof value==='string'&&value.startsWith(p));return prefix?(window.CloudshopNetwork?.base()||SUPABASE_URL)+'/storage/'+value.slice(prefix.length):value;};
 const update=node=>{if(node.nodeType!==1)return;for(const attr of ['src','href']){const value=node.getAttribute(attr);if(rewrite(value)!==value)node.setAttribute(attr,rewrite(value));}node.querySelectorAll('img[src],a[href]').forEach(n=>{for(const attr of ['src','href']){const value=n.getAttribute(attr);if(rewrite(value)!==value)n.setAttribute(attr,rewrite(value));}});};
 const observer=new MutationObserver(records=>{for(const r of records){if(r.type==='attributes'){const value=r.target.getAttribute(r.attributeName);if(rewrite(value)!==value)r.target.setAttribute(r.attributeName,rewrite(value));}else r.addedNodes.forEach(update);}});
 observer.observe(document.documentElement,{subtree:true,childList:true,attributes:true,attributeFilter:['src','href']});
 update(document.documentElement);window.addEventListener('cloudshop:network-route',()=>update(document.documentElement));
})();
