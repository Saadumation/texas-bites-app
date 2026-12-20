-- Texas Bites seed data. Menu & base prices from the public delivery listing;
-- option, drink and meal-upgrade prices are placeholders – edit to match the store.
-- The staff PIN starts as an unguessable random value. Set the real one afterwards with:
--   update texas_bites.settings set staff_pin_hash = extensions.crypt('YOUR_PIN', extensions.gen_salt('bf'));
-- (or change it any time from the app: Staff tab → Change staff PIN)

insert into texas_bites.settings (id, staff_pin_hash)
values (1, extensions.crypt(gen_random_uuid()::text, extensions.gen_salt('bf')))
on conflict (id) do nothing;

insert into texas_bites.menu_items (id, cat, name, price, emoji, descr, mods, flavor, tag, popular, sort) values
 ('smash','Burgers','Smash Burger',8.99,'🍔','Crispy-edged smashed beef patty, melted cheese, house sauce on a toasted bun.','burger',0,null,true,10),
 ('smash-combo','Burgers','Smash Burger Combo',21.99,'🍔🍔','Buy one, get one free — two Smash Burgers with fries.','burger_nomeal',0,'BOGO',false,20),
 ('spanish','Burgers','Spanish Smash Burger',9.99,'🌶️','Our smash burger with a Spanish-style twist and bold seasoning.','burger',0,null,false,30),
 ('hotdog','Hot Dogs','Hot Dog',7.99,'🌭','All-beef dog on a soft bun with your choice of toppings.','dog',0,null,false,40),
 ('spicy-dog','Hot Dogs','Spicy Hot Dog',8.99,'🌭🔥','Loaded with heat — jalapeños and spicy sauce.','dog',0,null,false,50),
 ('bites','Chicken Bites','Chicken Bites',9.99,'🍗','Crispy boneless chicken bites tossed in your choice of flavor.','bites',1,null,true,60),
 ('bites-combo','Chicken Bites','Chicken Bites Combo',23.99,'🍗🍟','Chicken bites with fries — a full meal.','bites',1,null,false,70),
 ('family','Chicken Bites','Family Platter',49.99,'👨‍👩‍👧‍👦','A big platter of chicken bites and fries for the whole crew. Pick two flavors.','bites',2,'Feeds 4+',false,80),
 ('fries','Sides','Fries',3.99,'🍟','Golden, crispy and salted just right.','fries',0,null,false,90),
 ('soda','Drinks','Fountain Drink',2.49,'🥤','Coke, Diet Coke, Sprite, Dr Pepper and more.','drink',0,null,false,100),
 ('lemonade','Drinks','Fresh Lemonade',3.49,'🍋','Sweet, tart and ice cold.','drink',0,null,false,110),
 ('water','Drinks','Bottled Water',1.99,'💧','16.9 oz bottled water.',null,0,null,false,120)
on conflict (id) do nothing;

insert into texas_bites.mods (group_id, id, name, price, meal, sort) values
 ('burger','meal','Make it a meal (fries + drink)',4.99,true,0),
 ('burger','patty','Extra patty',2.50,false,1),
 ('burger','bacon','Add bacon',1.50,false,2),
 ('burger','cheese','Extra cheese',0.75,false,3),
 ('burger','jal','Jalapeños',0.75,false,4),
 ('burger','noonion','No onions',0,false,5),
 ('burger','nopick','No pickles',0,false,6),
 ('burger_nomeal','patty','Extra patty',2.50,false,1),
 ('burger_nomeal','bacon','Add bacon',1.50,false,2),
 ('burger_nomeal','cheese','Extra cheese',0.75,false,3),
 ('burger_nomeal','jal','Jalapeños',0.75,false,4),
 ('burger_nomeal','noonion','No onions',0,false,5),
 ('burger_nomeal','nopick','No pickles',0,false,6),
 ('dog','meal','Make it a meal (fries + drink)',4.99,true,0),
 ('dog','chili','Add chili',1.00,false,1),
 ('dog','cheese','Add cheese',0.75,false,2),
 ('dog','jal','Jalapeños',0.75,false,3),
 ('dog','onion','Grilled onions',0,false,4),
 ('bites','sauce','Extra sauce',0.75,false,1),
 ('bites','ranch','Ranch dip',0.50,false,2),
 ('bites','side','Sauce on the side',0,false,3),
 ('fries','cajun','Cajun seasoning',0,false,1),
 ('fries','cheesef','Cheese fries',1.50,false,2),
 ('drink','noice','No ice',0,false,1)
on conflict do nothing;

insert into texas_bites.flavors (name, sort) values
 ('Buffalo',1),('BBQ',2),('Lemon Pepper',3),('Garlic Parmesan',4),('Honey Hot',5),('Plain',6)
on conflict do nothing;

insert into texas_bites.rewards (id, name, cost, item_id, emoji, sort) values
 ('r-fries','Free Fries',400,'fries','🍟',1),
 ('r-dog','Free Hot Dog',800,'hotdog','🌭',2),
 ('r-smash','Free Smash Burger',900,'smash','🍔',3),
 ('r-bites','Free Chicken Bites',1000,'bites','🍗',4),
 ('r-combo','Free Chicken Bites Combo',2400,'bites-combo','🍗🍟',5)
on conflict do nothing;

insert into texas_bites.tiers (name, min_spend, mult) values
 ('Bronze',0,1),('Silver',250,1.25),('Gold',600,1.5)
on conflict do nothing;
