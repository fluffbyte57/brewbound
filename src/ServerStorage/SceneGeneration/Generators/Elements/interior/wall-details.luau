local SG = require(game:GetService("ReplicatedStorage").SceneGeneration.SG)
local DP = require(game:GetService("ReplicatedStorage").SceneGeneration.DP)
local Attributes = {RailThickness=0.18}
return {
	Attributes = Attributes,
	Schema = { RailThickness = { shape = false } },
	OnGenerate = function(parameters, container)
		SG.into(container, function()
			        local A=SG.attributes({RailThickness=0.18})
			        SG.group("Herb Drying Rail",nil,function()
			            SG.box(11,A.RailThickness,0.35,SG.pos(8.5,10.7,-33.5),"oak")
			            for _,x in ipairs({3,14}) do
			                SG.segment(x,10.7,-33.5,x,11.5,-34.4,0.08,"iron")
			            end
			        end)
			        SG.group("Alchemist Name Plaque",nil,function()
			            local p=SG.box(7.5,1.55,0.15,SG.cframe(-2,10.25,-34.35,0,180,0),"oak")
			            local art=DP.decal("rbxassetid://107939278273200")
			            DP.applyDecalOnFace(p,p.CFrame.LookVector,art)
			        end)
			        SG.group("Pressed Botanical Study",nil,function()
			            local p=SG.box(2.4,3.1,0.12,SG.cframe(20,8,-34.35,0,180,0),"cream")
			            local art=DP.decal("rbxassetid://94399686470478")
			            DP.applyDecalOnFace(p,p.CFrame.LookVector,art)
			        end)
			        SG.group("Potion Glow and Brewing Steam",nil,function()
			            SG.light("point",SG.pos(-2,5.5,-32.7),{112,209,149},6,0.55)
			            SG.light("point",SG.pos(18,2.9,-32.6),{83,219,199},7,0.8)
			            SG.effect("steam",SG.pos(18,3.1,-32.6),1.1,{rate=5,color={178,215,193}})
			        end)

		end, parameters.Attributes, parameters.Size)
	end,
}
