/* Existing stored image URLs keep working through the same authenticated API route. */
(()=>{
 const old='https://tmxluzvymwldtxbaiekn.supabase.co/storage/';
 const rewrite=value=>typeof value==='string'&&value.startsWith(old)?SUPABASE_URL+'/storage/'+value.slice(old.length):value;
 const update=node=>{if(node.nodeType!==1)return;for(const attr of ['src','href']){const value=node.getAttribute(attr);if(value?.startsWith(old))node.setAttribute(attr,rewrite(value));}node.querySelectorAll('img[src],a[href]').forEach(n=>{for(const attr of ['src','href']){const value=n.getAttribute(attr);if(value?.startsWith(old))n.setAttribute(attr,rewrite(value));}});};
 const observer=new MutationObserver(records=>{for(const r of records){if(r.type==='attributes'){const value=r.target.getAttribute(r.attributeName);if(value?.startsWith(old))r.target.setAttribute(r.attributeName,rewrite(value));}else r.addedNodes.forEach(update);}});
 observer.observe(document.documentElement,{subtree:true,childList:true,attributes:true,attributeFilter:['src','href']});
 update(document.documentElement);
})();
