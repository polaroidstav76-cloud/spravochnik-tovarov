/* Cache only the public application shell; never API calls, user data or sales. */
(()=>{
 if(!('serviceWorker' in navigator)||!window.isSecureContext)return;
 const register=()=>navigator.serviceWorker.register(new URL('cloudshop-sw.js',location.href),{scope:'./',updateViaCache:'none'}).then(registration=>registration.update()).catch(()=>{});
 if(document.readyState==='complete')register();else window.addEventListener('load',register,{once:true});
 window.addEventListener('online',register);
})();
