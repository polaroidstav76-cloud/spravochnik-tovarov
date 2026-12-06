/* Pure checkout-only pricing. Catalog values and persisted orders are never rewritten. */
(function(root){
 const percent=value=>Number(value)===30?30:0;
 function price(value,pct){const n=Number(value)||0;return percent(pct)?Math.round((n*130+Number.EPSILON)/100):n;}
 function amount(item,pct){return item.manualLineTotal!=null?price(item.manualLineTotal,pct):Math.round((Number(item.quantity)||0)*price(item.unitPrice,pct)*100)/100;}
 function transport(item,pct){if(!percent(pct))return {...item};const manual=item.manual_line_total!=null?price(item.manual_line_total,pct):null;return {...item,unit_price:manual!=null&&Number(item.quantity)>0?Math.round(manual/Number(item.quantity)*100)/100:price(item.unit_price,pct),manual_line_total:manual};}
 root.SeasonalPricingCore={percent,price,amount,transport};
})(typeof window==='undefined'?globalThis:window);
